use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

use windows::core::PCWSTR;
use windows::Win32::Foundation::HWND;
use windows::Win32::Graphics::Gdi::{
    BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject,
    GetDC, ReleaseDC, SelectObject, SetBrushOrgEx, SetStretchBltMode, StretchBlt, BITMAPINFO,
    BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, DIB_RGB_COLORS, HALFTONE, HBITMAP, HDC, HGDIOBJ, SRCCOPY,
};
use windows::Win32::Media::MediaFoundation::{
    IMFAttributes, IMFSinkWriter, MFCreateAttributes, MFCreateMediaType, MFCreateMemoryBuffer,
    MFCreateSample, MFCreateSinkWriterFromURL, MFMediaType_Video, MFShutdown, MFStartup,
    MFVideoFormat_H264, MFVideoFormat_RGB32, MFVideoInterlace_Progressive, MFSTARTUP_FULL,
    MF_MT_AVG_BITRATE, MF_MT_FRAME_RATE, MF_MT_FRAME_SIZE, MF_MT_INTERLACE_MODE,
    MF_MT_MAJOR_TYPE, MF_MT_PIXEL_ASPECT_RATIO, MF_MT_SUBTYPE,
    MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, MF_VERSION,
};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};
use windows::Win32::UI::HiDpi::{
    SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows::Win32::UI::WindowsAndMessaging::{
    DrawIconEx, GetCursorInfo, GetIconInfo, CURSORINFO, CURSOR_SHOWING, DI_NORMAL, ICONINFO,
};

use crate::gif_enc::StreamingGifEncoder;
use crate::{
    compute_output_dimensions, emit_event, RecordArgs, RecordFormat, RecorderEvent, CMD_CANCEL,
    CMD_RUNNING,
};

fn pack_u64(hi: u32, lo: u32) -> u64 {
    (u64::from(hi) << 32) | u64::from(lo)
}

fn enable_per_monitor_dpi_awareness() {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

struct ScaleSourceSurface {
    dc: HDC,
    bmp: HBITMAP,
    old_obj: HGDIOBJ,
}

struct GdiRegionCapturer {
    screen_dc: HDC,
    out_dc: HDC,
    out_dib: HBITMAP,
    out_old_obj: HGDIOBJ,
    scale_src: Option<ScaleSourceSurface>,
    bits: *const u8,
    byte_len: usize,
    x: i32,
    y: i32,
    src_w: i32,
    src_h: i32,
    out_w: i32,
    out_h: i32,
    show_cursor: bool,
}

impl GdiRegionCapturer {
    #[allow(clippy::too_many_arguments)]
    fn new(
        x: i32,
        y: i32,
        src_w: u32,
        src_h: u32,
        out_w: u32,
        out_h: u32,
        top_down: bool,
        show_cursor: bool,
    ) -> Result<Self, String> {
        unsafe {
            let screen_dc = GetDC(HWND::default());
            if screen_dc.is_invalid() {
                return Err("获取屏幕设备上下文失败".to_string());
            }
            let out_dc = CreateCompatibleDC(screen_dc);
            if out_dc.is_invalid() {
                let _ = ReleaseDC(HWND::default(), screen_dc);
                return Err("创建内存设备上下文失败".to_string());
            }

            let bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: out_w as i32,
                    biHeight: if top_down {
                        -(out_h as i32)
                    } else {
                        out_h as i32
                    },
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    biSizeImage: 0,
                    biXPelsPerMeter: 0,
                    biYPelsPerMeter: 0,
                    biClrUsed: 0,
                    biClrImportant: 0,
                },
                bmiColors: [Default::default()],
            };

            let mut bits_ptr: *mut c_void = std::ptr::null_mut();
            let out_dib = CreateDIBSection(
                out_dc,
                &bmi,
                DIB_RGB_COLORS,
                &mut bits_ptr,
                None,
                0,
            )
            .map_err(|e| {
                let _ = DeleteDC(out_dc);
                let _ = ReleaseDC(HWND::default(), screen_dc);
                format!("创建录屏帧缓冲失败: {e}")
            })?;

            if bits_ptr.is_null() {
                let _ = DeleteObject(out_dib);
                let _ = DeleteDC(out_dc);
                let _ = ReleaseDC(HWND::default(), screen_dc);
                return Err("录屏帧缓冲指针为空".to_string());
            }

            let out_old_obj = SelectObject(out_dc, out_dib);

            let scale_src = if out_w != src_w || out_h != src_h {
                let src_dc = CreateCompatibleDC(screen_dc);
                if src_dc.is_invalid() {
                    let _ = SelectObject(out_dc, out_old_obj);
                    let _ = DeleteObject(out_dib);
                    let _ = DeleteDC(out_dc);
                    let _ = ReleaseDC(HWND::default(), screen_dc);
                    return Err("创建缩放源设备上下文失败".to_string());
                }
                let src_bmp = CreateCompatibleBitmap(screen_dc, src_w as i32, src_h as i32);
                if src_bmp.is_invalid() {
                    let _ = DeleteDC(src_dc);
                    let _ = SelectObject(out_dc, out_old_obj);
                    let _ = DeleteObject(out_dib);
                    let _ = DeleteDC(out_dc);
                    let _ = ReleaseDC(HWND::default(), screen_dc);
                    return Err("创建缩放源位图失败".to_string());
                }
                let src_old_obj = SelectObject(src_dc, src_bmp);
                let _ = SetStretchBltMode(out_dc, HALFTONE);
                let _ = SetBrushOrgEx(out_dc, 0, 0, None);
                Some(ScaleSourceSurface {
                    dc: src_dc,
                    bmp: src_bmp,
                    old_obj: src_old_obj,
                })
            } else {
                None
            };

            let byte_len = (out_w as usize) * (out_h as usize) * 4;
            Ok(Self {
                screen_dc,
                out_dc,
                out_dib,
                out_old_obj,
                scale_src,
                bits: bits_ptr as *const u8,
                byte_len,
                x,
                y,
                src_w: src_w as i32,
                src_h: src_h as i32,
                out_w: out_w as i32,
                out_h: out_h as i32,
                show_cursor,
            })
        }
    }

    fn capture_frame(&self) -> Result<&[u8], String> {
        unsafe {
            if let Some(src) = &self.scale_src {
                BitBlt(
                    src.dc,
                    0,
                    0,
                    self.src_w,
                    self.src_h,
                    self.screen_dc,
                    self.x,
                    self.y,
                    SRCCOPY | CAPTUREBLT,
                )
                .map_err(|e| format!("捕获屏幕区域失败: {e}"))?;

                if self.show_cursor {
                    self.draw_cursor_overlay(src.dc, self.src_w, self.src_h);
                }

                if !StretchBlt(
                    self.out_dc,
                    0,
                    0,
                    self.out_w,
                    self.out_h,
                    src.dc,
                    0,
                    0,
                    self.src_w,
                    self.src_h,
                    SRCCOPY,
                )
                .as_bool()
                {
                    return Err("缩放录制帧失败".to_string());
                }
            } else {
                BitBlt(
                    self.out_dc,
                    0,
                    0,
                    self.out_w,
                    self.out_h,
                    self.screen_dc,
                    self.x,
                    self.y,
                    SRCCOPY | CAPTUREBLT,
                )
                .map_err(|e| format!("捕获屏幕区域失败: {e}"))?;

                if self.show_cursor {
                    self.draw_cursor_overlay(self.out_dc, self.out_w, self.out_h);
                }
            }

            Ok(std::slice::from_raw_parts(self.bits, self.byte_len))
        }
    }

    unsafe fn draw_cursor_overlay(&self, target_dc: HDC, target_w: i32, target_h: i32) {
        let mut ci = CURSORINFO {
            cbSize: std::mem::size_of::<CURSORINFO>() as u32,
            ..Default::default()
        };
        if GetCursorInfo(&mut ci).is_err()
            || (ci.flags.0 & CURSOR_SHOWING.0) == 0
            || ci.hCursor.is_invalid()
        {
            return;
        }
        let mut hot_x = 0i32;
        let mut hot_y = 0i32;
        let mut icon_info = ICONINFO::default();
        if GetIconInfo(ci.hCursor, &mut icon_info).is_ok() {
            hot_x = icon_info.xHotspot as i32;
            hot_y = icon_info.yHotspot as i32;
            if !icon_info.hbmMask.is_invalid() {
                let _ = DeleteObject(icon_info.hbmMask);
            }
            if !icon_info.hbmColor.is_invalid() {
                let _ = DeleteObject(icon_info.hbmColor);
            }
        }
        let draw_x = ci.ptScreenPos.x - self.x - hot_x;
        let draw_y = ci.ptScreenPos.y - self.y - hot_y;
        if draw_x >= -64 && draw_y >= -64 && draw_x <= target_w + 64 && draw_y <= target_h + 64 {
            let _ = DrawIconEx(
                target_dc,
                draw_x,
                draw_y,
                ci.hCursor,
                0,
                0,
                0,
                None,
                DI_NORMAL,
            );
        }
    }
}

impl Drop for GdiRegionCapturer {
    fn drop(&mut self) {
        unsafe {
            if let Some(src) = self.scale_src.take() {
                let _ = SelectObject(src.dc, src.old_obj);
                let _ = DeleteObject(src.bmp);
                let _ = DeleteDC(src.dc);
            }
            let _ = SelectObject(self.out_dc, self.out_old_obj);
            let _ = DeleteObject(self.out_dib);
            let _ = DeleteDC(self.out_dc);
            let _ = ReleaseDC(HWND::default(), self.screen_dc);
        }
    }
}

struct MfGuard;

impl MfGuard {
    fn init() -> Result<Self, String> {
        unsafe {
            let hr = CoInitializeEx(None, COINIT_MULTITHREADED);
            if hr.is_err() {
                return Err(format!("初始化 COM 失败: {hr:?}"));
            }
            if let Err(err) = MFStartup(MF_VERSION, MFSTARTUP_FULL) {
                CoUninitialize();
                return Err(format!("初始化 MediaFoundation 失败: {err}"));
            }
            Ok(Self)
        }
    }
}

impl Drop for MfGuard {
    fn drop(&mut self) {
        unsafe {
            let _ = MFShutdown();
            CoUninitialize();
        }
    }
}

struct Mp4SinkWriter {
    // Field drop order is top-to-bottom: COM `writer` MUST drop BEFORE `_guard` calls MFShutdown/CoUninitialize.
    writer: IMFSinkWriter,
    stream_index: u32,
    _guard: MfGuard,
}

impl Mp4SinkWriter {
    fn create(path: &Path, width: u32, height: u32, fps: u32) -> Result<Self, String> {
        match Self::try_create(path, width, height, fps, true) {
            Ok(writer) => Ok(writer),
            Err(hw_err) => {
                // Hardware MFT can fail on remote desktop, VM GPUs, or older drivers;
                // cleanly remove any partial file and fall back to Windows software H.264 MFT.
                let _ = std::fs::remove_file(path);
                Self::try_create(path, width, height, fps, false).map_err(|sw_err| {
                    format!(
                        "初始化系统 H.264 编码器失败（硬编: {hw_err}；软编: {sw_err}），可尝试切换 GIF 格式或检查系统 Media Feature Pack"
                    )
                })
            }
        }
    }

    fn try_create(
        path: &Path,
        width: u32,
        height: u32,
        fps: u32,
        enable_hw: bool,
    ) -> Result<Self, String> {
        let guard = MfGuard::init()?;
        let wide: Vec<u16> = path
            .as_os_str()
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();

        unsafe {
            let mut attrs: Option<IMFAttributes> = None;
            MFCreateAttributes(&mut attrs, 1)
                .map_err(|e| format!("创建编码器属性失败: {e}"))?;
            let attrs = attrs.ok_or_else(|| "编码器属性为空".to_string())?;
            let _ = attrs.SetUINT32(
                &MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS,
                if enable_hw { 1 } else { 0 },
            );

            let writer = MFCreateSinkWriterFromURL(PCWSTR(wide.as_ptr()), None, Some(&attrs))
                .map_err(|e| format!("创建 MP4 写入器失败: {e}"))?;

            let out_type =
                MFCreateMediaType().map_err(|e| format!("创建输出媒体类型失败: {e}"))?;
            out_type
                .SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)
                .map_err(|e| format!("设置输出主类型失败: {e}"))?;
            out_type
                .SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_H264)
                .map_err(|e| format!("设置 H.264 编码器失败: {e}"))?;

            let bitrate = (u64::from(width) * u64::from(height) * u64::from(fps) / 4)
                .clamp(1_500_000, 14_000_000) as u32;
            out_type
                .SetUINT32(&MF_MT_AVG_BITRATE, bitrate)
                .map_err(|e| format!("设置码率失败: {e}"))?;
            out_type
                .SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)
                .map_err(|e| format!("设置逐行扫描模式失败: {e}"))?;
            out_type
                .SetUINT64(&MF_MT_FRAME_SIZE, pack_u64(width, height))
                .map_err(|e| format!("设置视频分辨率失败: {e}"))?;
            out_type
                .SetUINT64(&MF_MT_FRAME_RATE, pack_u64(fps, 1))
                .map_err(|e| format!("设置视频帧率失败: {e}"))?;
            out_type
                .SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack_u64(1, 1))
                .map_err(|e| format!("设置像素比例失败: {e}"))?;

            let stream_index = writer
                .AddStream(&out_type)
                .map_err(|e| format!("添加视频轨道失败: {e}"))?;

            let in_type =
                MFCreateMediaType().map_err(|e| format!("创建输入媒体类型失败: {e}"))?;
            in_type
                .SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)
                .map_err(|e| format!("设置输入主类型失败: {e}"))?;
            in_type
                .SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_RGB32)
                .map_err(|e| format!("设置输入像素格式失败: {e}"))?;
            in_type
                .SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)
                .map_err(|e| format!("设置输入扫描模式失败: {e}"))?;
            in_type
                .SetUINT64(&MF_MT_FRAME_SIZE, pack_u64(width, height))
                .map_err(|e| format!("设置输入分辨率失败: {e}"))?;
            in_type
                .SetUINT64(&MF_MT_FRAME_RATE, pack_u64(fps, 1))
                .map_err(|e| format!("设置输入帧率失败: {e}"))?;
            in_type
                .SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack_u64(1, 1))
                .map_err(|e| format!("设置输入像素比例失败: {e}"))?;

            writer
                .SetInputMediaType(stream_index, &in_type, None)
                .map_err(|e| format!("配置输入视频格式失败: {e}"))?;
            writer
                .BeginWriting()
                .map_err(|e| format!("启动 MP4 录制失败: {e}"))?;

            Ok(Self {
                writer,
                stream_index,
                _guard: guard,
            })
        }
    }

    fn write_frame(&self, pixels: &[u8], time_100ns: i64, dur_100ns: i64) -> Result<(), String> {
        unsafe {
            let buffer = MFCreateMemoryBuffer(pixels.len() as u32)
                .map_err(|e| format!("分配视频帧缓冲失败: {e}"))?;
            let mut dst_ptr: *mut u8 = std::ptr::null_mut();
            buffer
                .Lock(&mut dst_ptr, None, None)
                .map_err(|e| format!("锁定视频帧缓冲失败: {e}"))?;
            std::ptr::copy_nonoverlapping(pixels.as_ptr(), dst_ptr, pixels.len());
            let _ = buffer.Unlock();
            buffer
                .SetCurrentLength(pixels.len() as u32)
                .map_err(|e| format!("设置帧长度失败: {e}"))?;

            let sample = MFCreateSample().map_err(|e| format!("创建视频样本失败: {e}"))?;
            sample
                .AddBuffer(&buffer)
                .map_err(|e| format!("绑定帧缓冲失败: {e}"))?;
            sample
                .SetSampleTime(time_100ns)
                .map_err(|e| format!("设置帧时间戳失败: {e}"))?;
            sample
                .SetSampleDuration(dur_100ns)
                .map_err(|e| format!("设置帧时长失败: {e}"))?;
            self.writer
                .WriteSample(self.stream_index, &sample)
                .map_err(|e| format!("写入视频帧失败: {e}"))?;
            Ok(())
        }
    }

    fn finalize(self) -> Result<(), String> {
        let Self {
            writer,
            _guard,
            ..
        } = self;
        let res = unsafe {
            writer
                .Finalize()
                .map_err(|e| format!("封装 MP4 文件失败: {e}"))
        };
        drop(writer);
        drop(_guard);
        res
    }
}

pub fn run(args: &RecordArgs, control: &AtomicU8) -> Result<(), String> {
    enable_per_monitor_dpi_awareness();
    let src_w = (args.width & !1).max(16);
    let src_h = (args.height & !1).max(16);

    match args.format {
        RecordFormat::Mp4 => {
            let (out_w, out_h) = compute_output_dimensions(src_w, src_h, args.max_edge, false);
            run_mp4(args, src_w, src_h, out_w, out_h, control)
        }
        RecordFormat::Gif => {
            let (out_w, out_h) = compute_output_dimensions(src_w, src_h, args.max_edge, true);
            run_gif(args, src_w, src_h, out_w, out_h, control)
        }
    }
}

fn run_mp4(
    args: &RecordArgs,
    src_w: u32,
    src_h: u32,
    out_w: u32,
    out_h: u32,
    control: &AtomicU8,
) -> Result<(), String> {
    let capturer = GdiRegionCapturer::new(
        args.x,
        args.y,
        src_w,
        src_h,
        out_w,
        out_h,
        false,
        args.show_cursor,
    )?;
    let writer = Mp4SinkWriter::create(&args.output, out_w, out_h, args.fps)?;

    emit_event(&RecorderEvent::Started {
        width: out_w,
        height: out_h,
        fps: args.fps,
        format: "mp4".to_string(),
        output: args.output.to_string_lossy().to_string(),
    });

    let frame_period = Duration::from_secs_f64(1.0 / f64::from(args.fps));
    let start = Instant::now();
    let mut last_progress = start;
    let mut prev_ts_100ns: i64 = -1;
    let mut frames: u64 = 0;

    while control.load(Ordering::SeqCst) == CMD_RUNNING {
        let frame_start = Instant::now();
        let elapsed = frame_start.duration_since(start);
        let mut ts_100ns = (elapsed.as_nanos() / 100) as i64;
        if ts_100ns <= prev_ts_100ns {
            ts_100ns = prev_ts_100ns + 10_000;
        }
        let dur_100ns = (frame_period.as_nanos() / 100).max(10_000) as i64;

        let pixels = capturer.capture_frame()?;
        writer.write_frame(pixels, ts_100ns, dur_100ns)?;
        prev_ts_100ns = ts_100ns;
        frames += 1;

        if last_progress.elapsed() >= Duration::from_millis(400) {
            last_progress = Instant::now();
            emit_event(&RecorderEvent::Progress {
                elapsed_ms: start.elapsed().as_millis() as u64,
                frames,
            });
        }

        let spent = frame_start.elapsed();
        if let Some(remain) = frame_period.checked_sub(spent) {
            sleep_interruptible(remain, control);
        }
    }

    if control.load(Ordering::SeqCst) == CMD_CANCEL {
        drop(writer);
        let _ = std::fs::remove_file(&args.output);
        emit_event(&RecorderEvent::Cancelled);
        return Ok(());
    }

    let duration_ms = start.elapsed().as_millis() as u64;
    writer.finalize()?;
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
    src_w: u32,
    src_h: u32,
    out_w: u32,
    out_h: u32,
    control: &AtomicU8,
) -> Result<(), String> {
    let capturer = GdiRegionCapturer::new(
        args.x,
        args.y,
        src_w,
        src_h,
        out_w,
        out_h,
        true,
        args.show_cursor,
    )?;
    let mut encoder = StreamingGifEncoder::create(&args.output, out_w, out_h, Some(out_w.max(out_h)))?;
    let (enc_w, enc_h) = encoder.dimensions();

    emit_event(&RecorderEvent::Started {
        width: enc_w,
        height: enc_h,
        fps: args.fps,
        format: "gif".to_string(),
        output: args.output.to_string_lossy().to_string(),
    });

    let frame_period = Duration::from_secs_f64(1.0 / f64::from(args.fps));
    let nominal_delay_cs = ((100.0 / f64::from(args.fps)).round() as u16).max(2);
    let start = Instant::now();
    let mut last_progress = start;
    let mut frames: u64 = 0;

    while control.load(Ordering::SeqCst) == CMD_RUNNING {
        let frame_start = Instant::now();
        let pixels = capturer.capture_frame()?;
        let spent_capture = frame_start.elapsed();
        let delay_cs = (spent_capture.as_millis() / 10)
            .max(u128::from(nominal_delay_cs))
            .min(500) as u16;
        encoder.write_bgra_frame(pixels, delay_cs)?;
        frames += 1;

        if last_progress.elapsed() >= Duration::from_millis(400) {
            last_progress = Instant::now();
            emit_event(&RecorderEvent::Progress {
                elapsed_ms: start.elapsed().as_millis() as u64,
                frames,
            });
        }

        let spent = frame_start.elapsed();
        if let Some(remain) = frame_period.checked_sub(spent) {
            sleep_interruptible(remain, control);
        }
    }

    if control.load(Ordering::SeqCst) == CMD_CANCEL {
        drop(encoder);
        let _ = std::fs::remove_file(&args.output);
        emit_event(&RecorderEvent::Cancelled);
        return Ok(());
    }

    let duration_ms = start.elapsed().as_millis() as u64;
    drop(encoder);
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

fn sleep_interruptible(total: Duration, control: &AtomicU8) {
    let deadline = Instant::now() + total;
    while control.load(Ordering::SeqCst) == CMD_RUNNING {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        let step = (deadline - now).min(Duration::from_millis(12));
        std::thread::sleep(step);
    }
}
