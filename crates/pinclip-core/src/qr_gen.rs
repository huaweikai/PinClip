use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use image::{GrayImage, Luma};
use qrcodegen::{QrCode, QrCodeEcc};
use serde::Serialize;

const MAX_QR_BYTES: usize = 2000;
const QUIET_ZONE_MODULES: usize = 4;
const DEFAULT_TARGET_SIZE: u32 = 340;
const MIN_TARGET_SIZE: u32 = 200;
const MAX_TARGET_SIZE: u32 = 640;

static QR_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Serialize)]
pub struct GeneratedQrPng {
    pub png_path: String,
    pub width: u32,
    pub height: u32,
}

/// Renders UTF-8 text into a crisp black-on-white grayscale QR code image with ISO quiet zone.
pub fn render_qr_gray(text: &str, target_size: u32) -> Result<GrayImage, String> {
    if text.trim().is_empty() {
        return Err("qr_empty".to_string());
    }
    if text.len() > MAX_QR_BYTES {
        return Err("qr_too_long".to_string());
    }

    let qr = QrCode::encode_text(text, QrCodeEcc::Medium)
        .or_else(|_| QrCode::encode_text(text, QrCodeEcc::Low))
        .map_err(|_| "qr_too_long".to_string())?;

    let modules = qr.size().max(1) as usize;
    let total_modules = modules + QUIET_ZONE_MODULES * 2;
    let clamped_target = target_size.clamp(MIN_TARGET_SIZE, MAX_TARGET_SIZE) as usize;
    let scale = (clamped_target / total_modules).max(2);
    let img_side = (total_modules * scale) as u32;

    let mut img = GrayImage::from_pixel(img_side, img_side, Luma([255u8]));
    for my in 0..modules {
        for mx in 0..modules {
            if qr.get_module(mx as i32, my as i32) {
                let px0 = ((mx + QUIET_ZONE_MODULES) * scale) as u32;
                let py0 = ((my + QUIET_ZONE_MODULES) * scale) as u32;
                for dy in 0..(scale as u32) {
                    for dx in 0..(scale as u32) {
                        img.put_pixel(px0 + dx, py0 + dy, Luma([0u8]));
                    }
                }
            }
        }
    }

    Ok(img)
}

/// Generates a crisp QR PNG file inside the system temp directory for immediate Pin display.
/// The caller (PinWindow / PinPanelController) owns and deletes the file on window close.
pub fn generate_qr_temp_png(
    text: &str,
    target_size: Option<u32>,
) -> Result<GeneratedQrPng, String> {
    let img = render_qr_gray(text, target_size.unwrap_or(DEFAULT_TARGET_SIZE))?;
    let (width, height) = img.dimensions();

    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let seq = QR_SEQ.fetch_add(1, Ordering::Relaxed);
    let path: PathBuf =
        std::env::temp_dir().join(format!("pinclip_qr_{ts}_{}_{seq}.png", std::process::id()));

    img.save_with_format(&path, image::ImageFormat::Png)
        .map_err(|e| format!("写入二维码图片失败: {e}"))?;

    Ok(GeneratedQrPng {
        png_path: path.to_string_lossy().to_string(),
        width,
        height,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg(not(target_os = "macos"))]
    fn qr_round_trip_preserves_whitespace() {
        let text = "  demo\n";
        let image = render_qr_gray(text, DEFAULT_TARGET_SIZE).unwrap();
        let mut png = std::io::Cursor::new(Vec::new());
        image.write_to(&mut png, image::ImageFormat::Png).unwrap();
        assert_eq!(
            crate::translate::ocr::detect_qr_in_png_bytes(png.get_ref()).unwrap(),
            vec![text]
        );
    }

    #[test]
    fn generates_readable_qr_png_and_rejects_empty_or_oversized() {
        assert!(render_qr_gray("   ", 320).is_err());
        assert!(render_qr_gray(&"a".repeat(MAX_QR_BYTES + 1), 320).is_err());

        assert_ne!(
            render_qr_gray(" demo\n", 320).unwrap(),
            render_qr_gray("demo", 320).unwrap()
        );
        assert!(render_qr_gray(&format!(" {}", "a".repeat(MAX_QR_BYTES)), 320).is_err());
        let url = "https://github.com/PinClip/PinClip?tab=readme&lang=zh-CN";
        let generated = generate_qr_temp_png(url, Some(320)).expect("generate qr");
        assert!(generated.width >= 200 && generated.width == generated.height);
        let bytes = std::fs::read(&generated.png_path).expect("read generated png");
        let _ = std::fs::remove_file(&generated.png_path);
        assert!(bytes.starts_with(&[0x89, b'P', b'N', b'G']));

        #[cfg(not(target_os = "macos"))]
        {
            let decoded = crate::translate::ocr::detect_qr_in_png_bytes(&bytes).expect("decode qr");
            assert_eq!(decoded, vec![url.to_string()]);
        }
    }
}
