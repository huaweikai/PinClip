use std::ops::Range;
use std::path::Path;
use std::sync::OnceLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::translate::ocr::{
    recognize_png_text_only, OcrBlock,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PrivacyKind {
    Phone,
    Landline,
    IdCard,
    BankCard,
    Email,
    Passport,
    Person,
    Address,
    Secret,
    Avatar,
}

impl PrivacyKind {
    fn priority(self) -> u8 {
        match self {
            PrivacyKind::IdCard => 5,
            PrivacyKind::BankCard => 4,
            PrivacyKind::Email => 3,
            PrivacyKind::Phone => 2,
            PrivacyKind::Passport => 1,
            PrivacyKind::Landline => 0,
            PrivacyKind::Person => 2,
            PrivacyKind::Address => 1,
            PrivacyKind::Secret => 3,
            PrivacyKind::Avatar => 2,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PrivacyDetectOptions {
    pub include_text: bool,
    pub include_avatars: bool,
}

impl Default for PrivacyDetectOptions {
    fn default() -> Self {
        Self {
            include_text: true,
            include_avatars: true,
        }
    }
}

/// Normalized (0..1) privacy-sensitive region inside the cropped image.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PrivacyRegion {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub kind: PrivacyKind,
}

#[derive(Debug, Clone, Copy)]
struct RawMatch {
    start: usize,
    end: usize,
    kind: PrivacyKind,
}

struct Patterns {
    phone: Regex,
    landline: Regex,
    id_card: Regex,
    bank_card: Regex,
    email: Regex,
    passport: Regex,
    label_phone: Regex,
    label_id: Regex,
    label_bank: Regex,
}

static PATTERNS: OnceLock<Patterns> = OnceLock::new();

fn patterns() -> &'static Patterns {
    PATTERNS.get_or_init(|| Patterns {
        phone: Regex::new(r"(?:\+|00)86[ -]?1[3-9]\d(?:[ -]?\d){8}|1[3-9]\d(?:[ -]?\d){8}").unwrap(),
        landline: Regex::new(r"0(?:10|2\d|[3-9]\d{2})[ -]?\d{7,8}").unwrap(),
        id_card: Regex::new(r"[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx]").unwrap(),
        bank_card: Regex::new(r"\d(?:[ -]?\d){15,18}").unwrap(),
        email: Regex::new(r"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}").unwrap(),
        passport: Regex::new(r"[EG]\d{8}").unwrap(),
        label_phone: Regex::new(r"(?:手机号码?|手机|联系电话|电话|联系方式|(?i:Tel|Phone|Mobile))[ \t]*[:：]?[ \t]*(\+?[0-9][0-9 \-]{5,16}[0-9])").unwrap(),
        label_id: Regex::new(r"(?:身份证号码?|身份证|证件号码?|公民身份号码)[ \t]*[:：]?[ \t]*([0-9A-Za-z]{15,18})").unwrap(),
        label_bank: Regex::new(r"(?:银行卡号?|银行卡|卡号|账号|收款账号|付款账号|账户)[ \t]*[:：]?[ \t]*(\d(?:[ -]?\d){11,18})").unwrap(),
    })
}

/// Runs local OCR + built-in rules (no NER model) and returns privacy-sensitive regions.
pub fn detect_privacy_regions(png_bytes: &[u8]) -> Result<Vec<PrivacyRegion>, String> {
    let blocks = recognize_png_text_only(png_bytes)?;
    Ok(detect_in_blocks(&blocks))
}

/// Runs local OCR, built-in rules, the optional AstrLink NER pack, and optional avatar detection.
pub fn detect_privacy_regions_with_pack(
    png_bytes: &[u8],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Vec<PrivacyRegion>, String> {
    detect_privacy_regions_with_options(
        png_bytes,
        data_dir,
        bundled_packs_dir,
        PrivacyDetectOptions::default(),
    )
}

/// Compatibility path for callers that already have an encoded image.
pub fn detect_privacy_regions_with_options(
    png_bytes: &[u8],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
    options: PrivacyDetectOptions,
) -> Result<Vec<PrivacyRegion>, String> {
    use crate::privacy_scan::{DetectorStatus, PrivacyImage, PrivacyScan};

    if !options.include_text && !options.include_avatars {
        return Ok(Vec::new());
    }
    let decoded = image::load_from_memory(png_bytes).map_err(|err| err.to_string())?.into_rgba8();
    let (width, height) = decoded.dimensions();
    let mut pixels = decoded.into_raw();
    for pixel in pixels.as_chunks_mut::<4>().0 {
        pixel.swap(0, 2);
    }
    let image = PrivacyImage::from_bgra(&pixels, width, height)?;
    let result = PrivacyScan::default().scan(Some(image), data_dir, bundled_packs_dir, options);
    if options.include_text && result.ocr == DetectorStatus::Failed {
        return Err("Privacy OCR failed".into());
    }
    Ok(result.regions)
}

pub fn detect_in_blocks(blocks: &[OcrBlock]) -> Vec<PrivacyRegion> {
    let mut regions = collect_rule_regions(blocks);
    for block in blocks {
        regions.extend(mention_ranges(block, &[]).into_iter().map(|range| {
            region_for_bytes(
                block,
                &block.text,
                range.start,
                range.end,
                PrivacyKind::Person,
            )
        }));
    }
    merge_overlapping_regions(regions)
}

pub(crate) fn collect_rule_regions(blocks: &[OcrBlock]) -> Vec<PrivacyRegion> {
    let pats = patterns();
    let mut regions: Vec<PrivacyRegion> = Vec::new();

    for block in blocks {
        if block.text.trim().is_empty() || block.width <= 0.0 || block.height <= 0.0 {
            continue;
        }
        let text = block.text.as_str();
        let mut matches: Vec<RawMatch> = Vec::new();

        for m in pats.phone.find_iter(text) {
            if clean_boundaries(text, m.start(), m.end(), false) && valid_phone(m.as_str()) {
                matches.push(RawMatch { start: m.start(), end: m.end(), kind: PrivacyKind::Phone });
            }
        }
        for m in pats.landline.find_iter(text) {
            if clean_boundaries(text, m.start(), m.end(), false) && valid_landline(m.as_str()) {
                matches.push(RawMatch { start: m.start(), end: m.end(), kind: PrivacyKind::Landline });
            }
        }
        for m in pats.id_card.find_iter(text) {
            if clean_boundaries(text, m.start(), m.end(), false) && valid_id_card(m.as_str()) {
                matches.push(RawMatch { start: m.start(), end: m.end(), kind: PrivacyKind::IdCard });
            }
        }
        for m in pats.bank_card.find_iter(text) {
            if clean_boundaries(text, m.start(), m.end(), false) && valid_bank_card(m.as_str()) {
                matches.push(RawMatch { start: m.start(), end: m.end(), kind: PrivacyKind::BankCard });
            }
        }
        for m in pats.email.find_iter(text) {
            if clean_boundaries(text, m.start(), m.end(), true) {
                matches.push(RawMatch { start: m.start(), end: m.end(), kind: PrivacyKind::Email });
            }
        }
        for m in pats.passport.find_iter(text) {
            if clean_boundaries(text, m.start(), m.end(), false) {
                matches.push(RawMatch { start: m.start(), end: m.end(), kind: PrivacyKind::Passport });
            }
        }

        // Labeled context fallbacks: keep recall when OCR corrupts checksum digits or formats vary.
        for caps in pats.label_phone.captures_iter(text) {
            if let Some(value) = caps.get(1) {
                let digits = count_digits(value.as_str());
                if (7..=15).contains(&digits) && clean_boundaries(text, value.start(), value.end(), false) {
                    let kind = if value.as_str().trim_start_matches(['+', ' ', '-']).starts_with('0') {
                        PrivacyKind::Landline
                    } else {
                        PrivacyKind::Phone
                    };
                    matches.push(RawMatch { start: value.start(), end: value.end(), kind });
                }
            }
        }
        for caps in pats.label_id.captures_iter(text) {
            if let Some(value) = caps.get(1) {
                let v = value.as_str();
                let ok = (v.len() == 18 && v.chars().all(|c| c.is_ascii_digit() || c.eq_ignore_ascii_case(&'x')))
                    || (v.len() == 15 && v.chars().all(|c| c.is_ascii_digit()));
                if ok && clean_boundaries(text, value.start(), value.end(), false) {
                    matches.push(RawMatch { start: value.start(), end: value.end(), kind: PrivacyKind::IdCard });
                }
            }
        }
        for caps in pats.label_bank.captures_iter(text) {
            if let Some(value) = caps.get(1) {
                let digits = count_digits(value.as_str());
                if (12..=19).contains(&digits) && clean_boundaries(text, value.start(), value.end(), false) {
                    matches.push(RawMatch { start: value.start(), end: value.end(), kind: PrivacyKind::BankCard });
                }
            }
        }

        for raw in matches {
            regions.push(region_for_match(block, text, raw));
        }
    }

    regions
}

/// Chat clients typically separate mentions from the message with whitespace.
pub(crate) fn mention_ranges(block: &OcrBlock, sender_names: &[String]) -> Vec<Range<usize>> {
    let text = block.text.as_str();
    let mut mentions: Vec<Range<usize>> = Vec::new();
    if block.width <= 0.0 || block.height <= 0.0 || !text.contains(['@', '＠']) {
        return mentions;
    }
    let mut emails = patterns().email.find_iter(text).peekable();
    for (start, marker) in text.match_indices(['@', '＠']) {
        while emails.peek().is_some_and(|email| email.end() <= start) {
            emails.next();
        }
        let inside_email = emails.peek().is_some_and(|email| email.start() < start);
        let attached_to_ascii_word = text[..start]
            .chars()
            .next_back()
            .is_some_and(|ch| ch.is_ascii_alphanumeric() || ch == '_');
        let follows_mention = mentions.last().is_some_and(|mention| mention.end == start);
        if inside_email
            || (attached_to_ascii_word && !follows_mention && !has_word_gap(block, start))
        {
            continue;
        }

        let name_start = start + marker.len();
        if let Some(end) = sender_names
            .iter()
            .filter_map(|name| known_nickname_end(block, name_start, name))
            .max()
        {
            mentions.push(start..end);
            continue;
        }

        let mut end = name_start;
        for (offset, ch) in text[name_start..].char_indices() {
            if !is_nickname_char(ch) {
                break;
            }
            let byte = name_start + offset;
            if byte > name_start && has_word_gap(block, byte) {
                break;
            }
            end = byte + ch.len_utf8();
        }
        let nickname = text[name_start..end].trim_end_matches(['-', '.', '·', '’']);
        if nickname.chars().any(char::is_alphanumeric) {
            mentions.push(start..name_start + nickname.len());
        }
    }
    mentions
}

fn is_nickname_char(ch: char) -> bool {
    ch.is_alphanumeric() || matches!(ch, '_' | '-' | '.' | '·' | '’')
}

fn known_nickname_end(block: &OcrBlock, start: usize, nickname: &str) -> Option<usize> {
    // Only extend a mention with a sender name observed in this image. Ignore differences in
    // ordinary spaces inside that name, since OCR can drop them, and require a separate body.
    let text = &block.text[start..];
    let mut source = text.char_indices().peekable();
    let mut end = start;
    for expected in nickname.chars() {
        if expected.is_whitespace() {
            while source.peek().is_some_and(|&(_, ch)| ch == ' ') {
                source.next();
            }
        } else {
            let (offset, actual) = source.next()?;
            if matches!(expected, '@' | '＠') || !actual.eq_ignore_ascii_case(&expected) {
                return None;
            }
            end = start + offset + actual.len_utf8();
        }
    }
    let ends_with_punctuation = block.text[end..]
        .strip_prefix(['-', '.', '·', '’'])
        .is_some_and(|tail| tail.chars().next().is_none_or(char::is_whitespace));
    let boundary = source.peek().is_none_or(|&(_, ch)| !is_nickname_char(ch))
        || ends_with_punctuation
        || has_word_gap(block, end);
    (end > start && boundary).then_some(end)
}

fn has_word_gap(block: &OcrBlock, boundary: usize) -> bool {
    let right = block.spans.partition_point(|span| span.end <= boundary);
    let Some((before, after)) = right
        .checked_sub(1)
        .and_then(|left| block.spans.get(left).zip(block.spans.get(right)))
    else {
        return false;
    };
    before.end == boundary
        && after.start == boundary
        && after.x - (before.x + before.width) > before.width.max(after.width) * 0.52
}

pub(crate) fn region_for_bytes(
    block: &OcrBlock,
    text: &str,
    start: usize,
    end: usize,
    kind: PrivacyKind,
) -> PrivacyRegion {
    region_for_match(block, text, RawMatch { start, end, kind })
}

fn region_for_match(block: &OcrBlock, text: &str, raw: RawMatch) -> PrivacyRegion {
    let range = raw.start..raw.end;
    if let Some(region) = span_region(block, &range, raw.kind) {
        return region;
    }

    // Some native OCR results have no geometry for part of the line.
    let (start, end) = horizontal_fraction(text, range).unwrap_or((0.0, 1.0));
    bounded_region(
        block.x + start * block.width,
        block.y,
        block.x + end * block.width,
        block.y + block.height,
        raw.kind,
    )
}

fn span_region(block: &OcrBlock, range: &Range<usize>, kind: PrivacyKind) -> Option<PrivacyRegion> {
    let text = block.text.as_str();
    let matched = text.get(range.clone())?;
    if matched.trim().is_empty() {
        return None;
    }

    let mut left = f64::INFINITY;
    let mut top = f64::INFINITY;
    let mut right = f64::NEG_INFINITY;
    let mut bottom = f64::NEG_INFINITY;
    let mut covered = range.start;
    let spans = block
        .spans
        .iter()
        .skip_while(|span| span.end <= range.start);
    for span in spans.take_while(|span| span.start < range.end) {
        if span.width <= 0.0 || span.height <= 0.0 || span.start >= span.end {
            continue;
        }
        let start = span.start.max(range.start);
        let end = span.end.min(range.end);
        if start > covered && !text.get(covered..start)?.trim().is_empty() {
            return None;
        }

        // A word-level source can return one box for a match that covers only part of the word.
        let (x0, x1) = if start == span.start && end == span.end {
            (0.0, 1.0)
        } else {
            horizontal_fraction(
                text.get(span.start..span.end)?,
                start - span.start..end - span.start,
            )?
        };
        left = left.min(span.x + span.width * x0);
        top = top.min(span.y);
        right = right.max(span.x + span.width * x1);
        bottom = bottom.max(span.y + span.height);
        covered = covered.max(end);
    }

    (right > left && bottom > top && text.get(covered..range.end)?.trim().is_empty())
        .then(|| bounded_region(left, top, right, bottom, kind))
}

fn horizontal_fraction(text: &str, range: Range<usize>) -> Option<(f64, f64)> {
    let weight = |text: &str| text.chars().map(char_weight).sum::<f64>();
    let total = weight(text);
    if total <= 0.0 {
        return None;
    }
    let left = weight(text.get(..range.start)?) / total;
    let right = weight(text.get(..range.end)?) / total;
    Some((left, right))
}

fn bounded_region(
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,
    kind: PrivacyKind,
) -> PrivacyRegion {
    let x = left.clamp(0.0, 1.0);
    let y = top.clamp(0.0, 1.0);
    PrivacyRegion {
        x,
        y,
        width: right.clamp(x, 1.0) - x,
        height: bottom.clamp(y, 1.0) - y,
        kind,
    }
}

pub(crate) fn merge_overlapping_regions(regions: Vec<PrivacyRegion>) -> Vec<PrivacyRegion> {
    let mut merged: Vec<PrivacyRegion> = Vec::new();
    for region in regions {
        let mut current = region;
        loop {
            let mut absorbed = false;
            if let Some(pos) = merged.iter().position(|existing| rects_overlap(existing, &current)) {
                let existing = merged.swap_remove(pos);
                current = union_region(&existing, &current);
                absorbed = true;
            }
            if !absorbed {
                break;
            }
        }
        merged.push(current);
    }
    merged.sort_by(|a, b| a.y.total_cmp(&b.y).then_with(|| a.x.total_cmp(&b.x)));
    merged
}

fn rects_overlap(a: &PrivacyRegion, b: &PrivacyRegion) -> bool {
    let overlap_x = (a.x + a.width).min(b.x + b.width) - a.x.max(b.x);
    let overlap_y = (a.y + a.height).min(b.y + b.height) - a.y.max(b.y);
    overlap_x > 0.0001 && overlap_y > 0.0001
}

fn union_region(a: &PrivacyRegion, b: &PrivacyRegion) -> PrivacyRegion {
    let x = a.x.min(b.x);
    let y = a.y.min(b.y);
    let right = (a.x + a.width).max(b.x + b.width);
    let bottom = (a.y + a.height).max(b.y + b.height);
    let kind = if a.kind.priority() >= b.kind.priority() { a.kind } else { b.kind };
    PrivacyRegion { x, y, width: right - x, height: bottom - y, kind }
}

fn char_weight(ch: char) -> f64 {
    if ch.is_whitespace() {
        0.35
    } else if (ch as u32) >= 0x2E80 {
        1.0
    } else if ch.is_ascii_digit() || ch.is_ascii_uppercase() {
        0.6
    } else if ch.is_ascii_lowercase() {
        0.55
    } else {
        0.4
    }
}

fn count_digits(s: &str) -> usize {
    s.chars().filter(|c| c.is_ascii_digit()).count()
}

fn digits_only(s: &str) -> String {
    s.chars().filter(|c| c.is_ascii_digit()).collect()
}

fn clean_boundaries(text: &str, start: usize, end: usize, email: bool) -> bool {
    let before = text[..start].chars().next_back();
    let after = text[end..].chars().next();
    let is_word = |c: char| c.is_ascii_alphanumeric() || c == '_';
    if email {
        let bad_before = |c: char| is_word(c) || matches!(c, '.' | '%' | '+' | '-' | '@');
        let bad_after = |c: char| is_word(c) || matches!(c, '@' | '-');
        !before.is_some_and(bad_before) && !after.is_some_and(bad_after)
    } else {
        !before.is_some_and(is_word) && !after.is_some_and(is_word)
    }
}

fn valid_phone(raw: &str) -> bool {
    let digits = digits_only(raw);
    let local = if digits.len() == 13 && (digits.starts_with("86")) {
        &digits[2..]
    } else if digits.len() == 15 && digits.starts_with("0086") {
        &digits[4..]
    } else {
        digits.as_str()
    };
    local.len() == 11
        && local.as_bytes()[0] == b'1'
        && (b'3'..=b'9').contains(&local.as_bytes()[1])
        && local.bytes().all(|b| b.is_ascii_digit())
}

fn valid_landline(raw: &str) -> bool {
    let digits = digits_only(raw);
    (10..=12).contains(&digits.len()) && digits.starts_with('0')
}

fn valid_id_card(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    if bytes.len() != 18 {
        return false;
    }
    let Ok(region) = raw[..2].parse::<u32>() else {
        return false;
    };
    if !matches!(region, 11..=15 | 21..=23 | 31..=37 | 41..=46 | 50..=54 | 61..=65 | 71 | 81 | 82) {
        return false;
    }
    let Ok(year) = raw[6..10].parse::<u32>() else {
        return false;
    };
    let Ok(month) = raw[10..12].parse::<u32>() else {
        return false;
    };
    let Ok(day) = raw[12..14].parse::<u32>() else {
        return false;
    };
    if !(1900..=2099).contains(&year) || !(1..=12).contains(&month) {
        return false;
    }
    let max_day = days_in_month(year, month);
    if day == 0 || day > max_day {
        return false;
    }
    const WEIGHTS: [u32; 17] = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2];
    const CHECK_CODES: [char; 11] = ['1', '0', 'X', '9', '8', '7', '6', '5', '4', '3', '2'];
    let mut sum = 0u32;
    for (i, weight) in WEIGHTS.iter().enumerate() {
        let Some(d) = (bytes[i] as char).to_digit(10) else {
            return false;
        };
        sum += d * weight;
    }
    let expected = CHECK_CODES[(sum % 11) as usize];
    let actual = raw.chars().nth(17).map(|c| c.to_ascii_uppercase());
    actual == Some(expected)
}

fn days_in_month(year: u32, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            let leap = (year.is_multiple_of(4) && !year.is_multiple_of(100)) || year.is_multiple_of(400);
            if leap { 29 } else { 28 }
        }
        _ => 0,
    }
}

fn luhn_valid(digits: &str) -> bool {
    let mut sum = 0u32;
    let mut double = false;
    for byte in digits.bytes().rev() {
        let Some(mut d) = (byte as char).to_digit(10) else {
            return false;
        };
        if double {
            d *= 2;
            if d > 9 {
                d -= 9;
            }
        }
        sum += d;
        double = !double;
    }
    sum.is_multiple_of(10)
}

fn bank_bin_ok(digits: &str) -> bool {
    if digits.starts_with("62")
        || digits.starts_with("60")
        || digits.starts_with('4')
        || digits.starts_with("65")
        || digits.starts_with("35")
        || digits.starts_with("34")
        || digits.starts_with("37")
    {
        return true;
    }
    if digits.len() >= 2 {
        if let Ok(prefix2) = digits[..2].parse::<u32>() {
            if (51..=55).contains(&prefix2) {
                return true;
            }
        }
    }
    if digits.len() >= 4 {
        if let Ok(prefix4) = digits[..4].parse::<u32>() {
            if (2221..=2720).contains(&prefix4) {
                return true;
            }
        }
    }
    false
}

fn valid_bank_card(raw: &str) -> bool {
    let digits = digits_only(raw);
    (16..=19).contains(&digits.len()) && luhn_valid(&digits) && bank_bin_ok(&digits)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn block(text: &str) -> OcrBlock {
        OcrBlock {
            text: text.to_string(),
            x: 0.05,
            y: 0.10,
            width: 0.90,
            height: 0.05,
            bg_color: "transparent".to_string(),
            text_color: "transparent".to_string(),
            spans: Vec::new(),
        }
    }

    fn kinds(text: &str) -> Vec<PrivacyKind> {
        detect_in_blocks(&[block(text)]).into_iter().map(|r| r.kind).collect()
    }

    #[test]
    fn detects_structured_identifiers() {
        assert_eq!(kinds("手机号：13800138000"), vec![PrivacyKind::Phone]);
        assert_eq!(kinds("联系 138 0013 8000"), vec![PrivacyKind::Phone]);
        assert_eq!(kinds("tel +86 138-0013-8000"), vec![PrivacyKind::Phone]);
        assert_eq!(kinds("电话 0755-12345678"), vec![PrivacyKind::Landline]);
        assert_eq!(kinds("身份证 11010519491231002X"), vec![PrivacyKind::IdCard]);
        assert_eq!(kinds("卡号 4111 1111 1111 1111"), vec![PrivacyKind::BankCard]);
        assert_eq!(kinds("邮箱 test.user@example.com"), vec![PrivacyKind::Email]);
        assert_eq!(kinds("护照 E12345678"), vec![PrivacyKind::Passport]);
    }

    #[test]
    fn rejects_ordinary_numbers_and_invalid_checksums() {
        assert!(kinds("订单号 20261226123456").is_empty());
        assert!(kinds("日期 2026-12-26").is_empty());
        assert!(kinds("数量 12345 单价 67").is_empty());
        assert!(kinds("编号 110105194912310021").is_empty());
        assert!(kinds("4111111111111112").is_empty());
        assert!(kinds("4111 1111 1111 1112").is_empty());
        assert!(kinds("1234567890123456789").is_empty());
        assert!(kinds("trace e12345678").is_empty());
    }

    #[test]
    fn labeled_fields_tolerate_checksum_errors_and_landlines() {
        assert_eq!(kinds("身份证号：110105194912310021"), vec![PrivacyKind::IdCard]);
        assert_eq!(kinds("银行卡号：6222 0212 3456 7890"), vec![PrivacyKind::BankCard]);
        assert_eq!(kinds("电话：010-88886666"), vec![PrivacyKind::Landline]);
        assert_eq!(kinds("phone: 138001380"), vec![PrivacyKind::Phone]);
        assert_eq!(kinds("TEL: 010-88886666"), vec![PrivacyKind::Landline]);
    }

    #[test]
    fn maps_substring_regions_inside_mixed_cjk_line() {
        let regions = detect_in_blocks(&[block("请联系张先生 13800138000 处理")]);
        assert_eq!(regions.len(), 1);
        let r = &regions[0];
        assert_eq!(r.kind, PrivacyKind::Phone);
        assert!(r.x >= 0.05 && r.x + r.width <= 0.9501);
        assert!(r.x > 0.05);
        assert!(r.x + r.width < 0.95);
        assert!((r.y - 0.10).abs() < 1e-9);
    }

    #[test]
    fn detects_multiple_fields_and_merges_overlaps() {
        let regions = detect_in_blocks(&[block("邮箱 a13800138000@test.com 电话 0755-12345678")]);
        assert_eq!(regions.len(), 2);
        assert!(regions.iter().any(|r| r.kind == PrivacyKind::Email));
        assert!(regions.iter().any(|r| r.kind == PrivacyKind::Landline));
        for pair in regions.windows(2) {
            assert!(!rects_overlap(&pair[0], &pair[1]));
        }
    }

    #[test]
    fn separate_mentions_cover_the_whole_nickname_even_without_ner() {
        let line = block("@river ＠小林@夏 一起试试 name@example.com");
        let mentions = mention_ranges(&line, &[])
            .into_iter()
            .map(|range| &line.text[range])
            .collect::<Vec<_>>();
        assert_eq!(mentions, ["@river", "＠小林", "@夏"]);
        let kinds = kinds(&line.text);
        assert_eq!(
            kinds
                .iter()
                .filter(|&&kind| kind == PrivacyKind::Person)
                .count(),
            3
        );
        assert!(kinds.contains(&PrivacyKind::Email));
    }

    #[test]
    fn uses_observed_sender_names_to_keep_internal_spaces() {
        let names = vec!["River".into(), "River Stone".into(), "小林".into()];
        let line = block("@river Stone. 请看 ＠小林 好");
        let mentions: Vec<_> = mention_ranges(&line, &names)
            .into_iter()
            .map(|range| &line.text[range])
            .collect();
        assert_eq!(mentions, ["@river Stone", "＠小林"]);

        let line = block("@River Stonebridge 请看");
        let mentions = mention_ranges(&line, &names);
        assert_eq!(&line.text[mentions[0].clone()], "@River");
    }

    #[test]
    fn detects_a_mention_after_an_ocr_dropped_leading_space() {
        use crate::translate::ocr::OcrSpan;
        let mut line = block("Hi@小林 好");
        line.spans = [(0, 2, 0.10, 0.04), (2, 3, 0.18, 0.04)]
            .into_iter()
            .map(|(start, end, x, width)| OcrSpan {
                start,
                end,
                x,
                y: 0.10,
                width,
                height: 0.05,
            })
            .collect();
        assert_eq!(mention_ranges(&line, &[]), vec![2..9]);
    }

    #[test]
    fn uses_word_geometry_and_stops_at_the_neighboring_body() {
        use crate::translate::ocr::OcrSpan;
        let mut line = block("@小林 好");
        line.spans = [
            (0, 1, 0.10, 0.04),
            (1, 4, 0.15, 0.08),
            (4, 7, 0.24, 0.08),
            (8, 11, 0.38, 0.09),
        ]
        .into_iter()
        .map(|(start, end, x, width)| OcrSpan {
            start,
            end,
            x,
            y: 0.12,
            width,
            height: 0.03,
        })
        .collect();
        let regions = detect_in_blocks(&[line]);
        assert_eq!(regions.len(), 1);
        let mask = &regions[0];
        assert!((mask.x - 0.10).abs() < 1e-9);
        assert!((mask.x + mask.width - 0.32).abs() < 1e-9);
    }

    #[test]
    fn uses_a_visible_gap_when_ocr_drops_the_separator() {
        use crate::translate::ocr::OcrSpan;
        let mut line = block("@小林好");
        line.spans = [
            (0, 1, 0.10, 0.03),
            (1, 4, 0.14, 0.04),
            (4, 7, 0.19, 0.04),
            (7, 10, 0.27, 0.04),
        ]
        .into_iter()
        .map(|(start, end, x, width)| OcrSpan {
            start,
            end,
            x,
            y: 0.10,
            width,
            height: 0.05,
        })
        .collect();
        assert_eq!(mention_ranges(&line, &[]), vec![0..7]);
    }

    #[test]
    fn luhn_and_id_checks() {
        assert!(luhn_valid("4111111111111111"));
        assert!(!luhn_valid("4111111111111112"));
        assert!(valid_id_card("11010519491231002X"));
        assert!(!valid_id_card("110105194912310021"));
        assert!(!valid_id_card("99010519491231002X"));
    }
}
