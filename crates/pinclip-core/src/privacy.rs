use std::path::Path;
use std::sync::OnceLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::translate::ocr::{
    recognize_png_text_only, recognize_png_text_only_with_pack, OcrBlock,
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

/// Runs local OCR, built-in rules and the optional AstrLink NER pack (when installed) and fuses the results.
pub fn detect_privacy_regions_with_pack(
    png_bytes: &[u8],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Vec<PrivacyRegion>, String> {
    let blocks = recognize_png_text_only_with_pack(png_bytes, data_dir, bundled_packs_dir)?;
    let mut regions = collect_rule_regions(&blocks);
    regions.extend(crate::privacy_ner::detect_regions(
        &blocks,
        data_dir,
        bundled_packs_dir,
    ));
    Ok(merge_overlapping_regions(regions))
}

pub fn detect_in_blocks(blocks: &[OcrBlock]) -> Vec<PrivacyRegion> {
    merge_overlapping_regions(collect_rule_regions(blocks))
}

fn collect_rule_regions(blocks: &[OcrBlock]) -> Vec<PrivacyRegion> {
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
    let whole = PrivacyRegion {
        x: block.x.clamp(0.0, 1.0),
        y: block.y.clamp(0.0, 1.0),
        width: block.width.clamp(0.0, 1.0),
        height: block.height.clamp(0.0, 1.0),
        kind: raw.kind,
    };

    let chars: Vec<(usize, usize, f64)> = text
        .char_indices()
        .map(|(idx, ch)| (idx, idx + ch.len_utf8(), char_weight(ch)))
        .collect();
    let total: f64 = chars.iter().map(|(_, _, w)| *w).sum();
    if total <= 0.0 {
        return whole;
    }

    let mut first: Option<usize> = None;
    let mut last = 0usize;
    let mut matched_weight = 0.0;
    let mut matched_count = 0usize;
    for (i, (byte_start, byte_end, weight)) in chars.iter().enumerate() {
        if *byte_end > raw.start && *byte_start < raw.end {
            if first.is_none() {
                first = Some(i);
            }
            last = i;
            matched_weight += *weight;
            matched_count += 1;
        }
    }
    let Some(first_idx) = first else {
        return whole;
    };

    // Long matches cover most of the line: mask the whole line block to avoid leaking edges.
    if matched_weight / total >= 0.6 {
        return whole;
    }

    let prefix_before: f64 = chars[..first_idx].iter().map(|(_, _, w)| *w).sum();
    let prefix_after: f64 = chars[..=last].iter().map(|(_, _, w)| *w).sum();
    let avg_char = matched_weight / matched_count.max(1) as f64;
    let pad = avg_char * 0.35;
    let left_frac = ((prefix_before - pad).max(0.0)) / total;
    let right_frac = ((prefix_after + pad).min(total)) / total;

    let x = (block.x + left_frac * block.width).clamp(0.0, 1.0);
    let width = (((right_frac - left_frac) * block.width).max(0.005)).min(1.0 - x);
    PrivacyRegion {
        x,
        y: block.y.clamp(0.0, 1.0),
        width,
        height: block.height.clamp(0.0, 1.0),
        kind: raw.kind,
    }
}

fn merge_overlapping_regions(regions: Vec<PrivacyRegion>) -> Vec<PrivacyRegion> {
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
    fn luhn_and_id_checks() {
        assert!(luhn_valid("4111111111111111"));
        assert!(!luhn_valid("4111111111111112"));
        assert!(valid_id_card("11010519491231002X"));
        assert!(!valid_id_card("110105194912310021"));
        assert!(!valid_id_card("99010519491231002X"));
    }
}
