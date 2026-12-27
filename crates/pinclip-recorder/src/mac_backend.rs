use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

use crate::gif_enc::StreamingGifEncoder;
use crate::{emit_event, RecordArgs, RecordFormat, RecorderEvent, CMD_CANCEL, CMD_RUNNING};

type GifFrameCallback =
    extern "C" fn(ctx: *mut c_void, bgra: *const u8, width: u32, height: u32, elapsed_ms: u64);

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

    fn pinclip_mac_rec_stop(
        handle: *mut c_void,
        cancel: bool,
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
    nominal_delay_cs: u16,
    last_elapsed_ms: Option<u64>,
    frames: u64,
    error: Option<String>,
}

extern "C" fn on_gif_frame(
    ctx: *mut c_void,
    bgra: *const u8,
    width: u32,
    height: u32,
    elapsed_ms: u64,
) {
    if ctx.is_null() || bgra.is_null() || width == 0 || height == 0 {
        return;
    }
    let state = unsafe { &mut *(ctx as *mut GifCallbackState) };
    if state.error.is_some() {
        return;
    }
    if state.encoder.is_none() {
        match StreamingGifEncoder::create(&state.output_path, width, height, Some(width.max(height))) {
            Ok(enc) => state.encoder = Some(enc),
            Err(err) => {
                state.error = Some(err);
                return;
            }
        }
    }
    let delay_cs = match state.last_elapsed_ms {
        Some(prev) => ((elapsed_ms.saturating_sub(prev)) / 10)
            .max(u64::from(state.nominal_delay_cs))
            .min(500) as u16,
        None => state.nominal_delay_cs,
    };
    state.last_elapsed_ms = Some(elapsed_ms);
    let len = (width as usize) * (height as usize) * 4;
    let slice = unsafe { std::slice::from_raw_parts(bgra, len) };
    if let Some(enc) = state.encoder.as_mut() {
        if let Err(err) = enc.write_bgra_frame(slice, delay_cs) {
            state.error = Some(err);
            return;
        }
        state.frames += 1;
    }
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

    emit_event(&RecorderEvent::Started {
        width: px_w,
        height: px_h,
        fps: args.fps,
        format: "mp4".to_string(),
        output: args.output.to_string_lossy().to_string(),
    });

    let start = Instant::now();
    let mut last_progress = start;
    while control.load(Ordering::SeqCst) == CMD_RUNNING {
        std::thread::sleep(Duration::from_millis(30));
        if last_progress.elapsed() >= Duration::from_millis(400) {
            last_progress = Instant::now();
            let frames = unsafe { pinclip_mac_rec_frame_count(handle) };
            emit_event(&RecorderEvent::Progress {
                elapsed_ms: start.elapsed().as_millis() as u64,
                frames,
            });
        }
    }

    let cancelled = control.load(Ordering::SeqCst) == CMD_CANCEL;
    let frames = unsafe { pinclip_mac_rec_frame_count(handle) };
    let duration_ms = start.elapsed().as_millis() as u64;
    let mut stop_err: *mut c_char = std::ptr::null_mut();
    let ok = unsafe { pinclip_mac_rec_stop(handle, cancelled, &mut stop_err) };

    if cancelled {
        let _ = std::fs::remove_file(&args.output);
        emit_event(&RecorderEvent::Cancelled);
        return Ok(());
    }
    if !ok {
        return Err(unsafe { take_error(stop_err, "封装 MP4 文件失败") });
    }

    let bytes = std::fs::metadata(&args.output).map(|m| m.len()).unwrap_or(0);
    emit_event(&RecorderEvent::Finished {
        path: args.output.to_string_lossy().to_string(),
        duration_ms,
        frames,
        bytes,
        format: "mp4".to_string(),
    });
    Ok(())
}

fn run_gif(
    args: &RecordArgs,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    control: &AtomicU8,
) -> Result<(), String> {
    let nominal_delay_cs = ((100.0 / f64::from(args.fps)).round() as u16).max(2);
    let mut gif_state = Box::new(GifCallbackState {
        encoder: None,
        output_path: args.output.clone(),
        nominal_delay_cs,
        last_elapsed_ms: None,
        frames: 0,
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

    emit_event(&RecorderEvent::Started {
        width: px_w,
        height: px_h,
        fps: args.fps,
        format: "gif".to_string(),
        output: args.output.to_string_lossy().to_string(),
    });

    let start = Instant::now();
    let mut last_progress = start;
    while control.load(Ordering::SeqCst) == CMD_RUNNING {
        std::thread::sleep(Duration::from_millis(30));
        if last_progress.elapsed() >= Duration::from_millis(400) {
            last_progress = Instant::now();
            let frames = unsafe { pinclip_mac_rec_frame_count(handle) };
            emit_event(&RecorderEvent::Progress {
                elapsed_ms: start.elapsed().as_millis() as u64,
                frames,
            });
        }
    }

    let cancelled = control.load(Ordering::SeqCst) == CMD_CANCEL;
    let duration_ms = start.elapsed().as_millis() as u64;
    let mut stop_err: *mut c_char = std::ptr::null_mut();
    let _ = unsafe { pinclip_mac_rec_stop(handle, cancelled, &mut stop_err) };
    if !stop_err.is_null() {
        unsafe { pinclip_mac_rec_free_cstr(stop_err) };
    }

    let frames = gif_state.frames;
    let err = gif_state.error.take();
    // Drop encoder to flush GIF trailer before checking file size.
    gif_state.encoder = None;

    if cancelled {
        let _ = std::fs::remove_file(&args.output);
        emit_event(&RecorderEvent::Cancelled);
        return Ok(());
    }
    if let Some(msg) = err {
        let _ = std::fs::remove_file(&args.output);
        return Err(msg);
    }

    let bytes = std::fs::metadata(&args.output).map(|m| m.len()).unwrap_or(0);
    emit_event(&RecorderEvent::Finished {
        path: args.output.to_string_lossy().to_string(),
        duration_ms,
        frames,
        bytes,
        format: "gif".to_string(),
    });
    Ok(())
}
