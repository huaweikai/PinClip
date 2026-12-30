use std::{fs::File, io::BufReader, path::Path};

use crate::privacy_scan::PrivacyImage;

const MAX_EDGE: u32 = 1600;

/// Clipboard PNGs use ordinary scanlines. Sample those rows into a bounded, top-down BGRA image.
pub(super) fn recognize(
    path: &Path,
    is_current: impl Fn() -> bool,
) -> Result<Vec<crate::translate::ocr::OcrBlock>, String> {
    let file = File::open(path).map_err(|err| err.to_string())?;
    let mut decoder = png::Decoder::new(BufReader::new(file));
    decoder.set_transformations(png::Transformations::normalize_to_color8());
    let mut reader = decoder.read_info().map_err(|err| err.to_string())?;
    let info = reader.info();
    let (source_width, source_height) = (info.width, info.height);
    let long_edge = source_width.max(source_height);
    if info.interlaced || long_edge == 0 || long_edge > 32768 {
        return Err("Unsupported clipboard PNG layout".into());
    }
    let (color, _) = reader.output_color_type();
    let width = (source_width * MAX_EDGE.min(long_edge) / long_edge).max(1);
    let height = (source_height * MAX_EDGE.min(long_edge) / long_edge).max(1);
    let channels = color.samples();
    let mut pixels = Vec::with_capacity(PrivacyImage::byte_len(width, height)?);
    let mut y = 0;
    for source_y in 0..source_height {
        if source_y % 64 == 0 && !is_current() {
            return Ok(Vec::new());
        }
        let row = reader
            .next_row()
            .map_err(|err| err.to_string())?
            .ok_or("Incomplete clipboard PNG")?;
        if source_y != y * source_height / height {
            continue;
        }
        for x in 0..width {
            let offset = (x * source_width / width) as usize * channels;
            let pixel = &row.data()[offset..offset + channels];
            let (r, g, b, a) = match pixel {
                [r, g, b, a] => (*r, *g, *b, *a),
                [r, g, b] => (*r, *g, *b, 255),
                [l, a] => (*l, *l, *l, *a),
                [l] => (*l, *l, *l, 255),
                _ => return Err("Unsupported clipboard PNG colors".into()),
            };
            let on_white = |v: u8| 255 - ((255 - u16::from(v)) * u16::from(a) / 255) as u8;
            pixels.extend_from_slice(&[on_white(b), on_white(g), on_white(r), 255]);
        }
        y += 1;
        if y == height {
            break;
        }
    }
    if !is_current() {
        return Ok(Vec::new());
    }
    let image = PrivacyImage::from_bgra(&pixels, width, height)?;
    crate::translate::ocr::recognize_system_bgra_text(image)
}
