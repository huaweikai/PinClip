use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

const MAX_LCS_CELLS: usize = 250_000;
const MAX_INLINE_CHARS: usize = 600;
const MAX_PAIRED_BLOCK: usize = 24;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffSpan {
    pub text: String,
    pub changed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffLine {
    /// "equal" | "removed" | "added" | "fold"
    pub kind: String,
    pub left_line: Option<usize>,
    pub right_line: Option<usize>,
    pub text: String,
    pub spans: Vec<DiffSpan>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TextDiffResult {
    pub identical: bool,
    pub can_semantic_json: bool,
    pub semantic_json_applied: bool,
    pub added_lines: usize,
    pub removed_lines: usize,
    pub unchanged_lines: usize,
    pub lines: Vec<DiffLine>,
    pub truncated: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RawOp {
    Equal(usize, usize),
    Removed(usize),
    Added(usize),
}

fn normalize_newlines(input: &str) -> String {
    if !input.contains('\r') {
        return input.to_string();
    }
    input.replace("\r\n", "\n").replace('\r', "\n")
}

fn canonicalize_json(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut entries: Vec<(String, Value)> = map
                .into_iter()
                .map(|(k, v)| (k, canonicalize_json(v)))
                .collect();
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            let mut sorted = Map::with_capacity(entries.len());
            for (k, v) in entries {
                sorted.insert(k, v);
            }
            Value::Object(sorted)
        }
        Value::Array(items) => Value::Array(items.into_iter().map(canonicalize_json).collect()),
        other => other,
    }
}

fn parse_structured_json(raw: &str) -> Option<Value> {
    let trimmed = raw.trim();
    if !(trimmed.starts_with('{') || trimmed.starts_with('[')) {
        return None;
    }
    // A map silently discards duplicate keys. Fall back to raw text whenever
    // the parsed structure does not account for every object member.
    let mut keys = 0;
    let mut separators = 0;
    let mut quoted = false;
    let mut escaped = false;
    for ch in trimmed.bytes() {
        if escaped {
            escaped = false;
            continue;
        }
        match ch {
            b'\\' if quoted => escaped = true,
            b'"' => quoted = !quoted,
            b':' if !quoted => keys += 1,
            b',' | b'[' | b'{' if !quoted => separators += 1,
            _ => {}
        }
    }
    // Bound expansion before constructing very large arrays of scalar values.
    if separators > MAX_LINES {
        return None;
    }
    fn members(v: &Value) -> usize {
        match v {
            Value::Object(m) => m.len() + m.values().map(members).sum::<usize>(),
            Value::Array(a) => a.iter().map(members).sum(),
            _ => 0,
        }
    }
    let v: Value = serde_json::from_str(trimmed).ok()?;
    (members(&v) == keys).then_some(v)
}

// Limit work before allocating per-line objects or a JSON tree. Large comparisons
// which exceed the edit budget fail explicitly instead of inventing replacements.
const MAX_BYTES: usize = 2 * 1024 * 1024;
const MAX_LINES: usize = 100_000;
const MAX_PREVIEW_LINES: usize = 1200;
const LIMIT: &str = "diff_limit";

pub fn diff_texts(left: &str, right: &str, semantic: bool) -> Result<TextDiffResult, String> {
    compare(
        left,
        right,
        semantic,
        |ops, a, b, can_semantic_json, semantic_json_applied| {
            let mut added_lines = 0;
            let mut removed_lines = 0;
            let mut unchanged_lines = 0;
            let mut lines = Vec::new();
            let mut truncated = false;
            let mut bytes = 0;
            let mut i = 0;
            while i < ops.len() {
                let (kind, left_line, right_line, text) = match ops[i] {
                    RawOp::Equal(l, r) => {
                        // For long equal runs keep the first and last three context lines.
                        if ops.len() > MAX_PREVIEW_LINES
                            && i >= 3
                            && ops[i - 3..i]
                                .iter()
                                .all(|op| matches!(op, RawOp::Equal(..)))
                        {
                            let run = ops[i..]
                                .iter()
                                .take_while(|op| matches!(op, RawOp::Equal(..)))
                                .count();
                            if run > 4 {
                                unchanged_lines += run - 3;
                                i += run - 3;
                                if lines.len() < MAX_PREVIEW_LINES && !truncated {
                                    lines.push(DiffLine {
                                        kind: "fold".into(),
                                        left_line: None,
                                        right_line: None,
                                        text: format!("… {} …", run - 3),
                                        spans: vec![],
                                    });
                                }
                                continue;
                            }
                        }
                        unchanged_lines += 1;
                        ("equal", Some(l + 1), Some(r + 1), a[l])
                    }
                    RawOp::Removed(l) => {
                        removed_lines += 1;
                        ("removed", Some(l + 1), None, a[l])
                    }
                    RawOp::Added(r) => {
                        added_lines += 1;
                        ("added", None, Some(r + 1), b[r])
                    }
                };
                i += 1;
                bytes += text.len();
                if lines.len() >= MAX_PREVIEW_LINES || bytes > 512 * 1024 {
                    truncated = true;
                    continue;
                }
                lines.push(DiffLine {
                    kind: kind.into(),
                    left_line,
                    right_line,
                    text: text.into(),
                    spans: vec![],
                });
            }
            enrich_inline_highlights(&mut lines);
            TextDiffResult {
                identical: added_lines == 0 && removed_lines == 0,
                can_semantic_json,
                semantic_json_applied,
                added_lines,
                removed_lines,
                unchanged_lines,
                lines,
                truncated,
            }
        },
    )
}

/// Recompute from the exact input snapshot only when the user exports the full diff.
pub fn diff_patch(left: &str, right: &str, semantic: bool) -> Result<String, String> {
    compare(left, right, semantic, |ops, a, b, _, _| {
        let mut patch = String::new();
        for (i, op) in ops.iter().enumerate() {
            let (marker, text) = match *op {
                RawOp::Equal(l, _) => (' ', a[l]),
                RawOp::Removed(l) => ('-', a[l]),
                RawOp::Added(r) => ('+', b[r]),
            };
            if i > 0 {
                patch.push('\n');
            }
            patch.push(marker);
            patch.push_str(text);
        }
        patch
    })
}

fn compare<T>(
    left_raw: &str,
    right_raw: &str,
    semantic_json: bool,
    render: impl FnOnce(&[RawOp], &[&str], &[&str], bool, bool) -> T,
) -> Result<T, String> {
    if left_raw.len() + right_raw.len() > MAX_BYTES {
        return Err(LIMIT.into());
    }
    let left_json = parse_structured_json(left_raw);
    let right_json = left_json
        .as_ref()
        .and_then(|_| parse_structured_json(right_raw));
    let can_semantic_json = left_json.is_some() && right_json.is_some();

    let (left_norm, right_norm, semantic_json_applied) =
        match (semantic_json, left_json, right_json) {
            (true, Some(lv), Some(rv)) => {
                let l_pretty =
                    serde_json::to_string_pretty(&canonicalize_json(lv)).map_err(|_| LIMIT)?;
                let r_pretty =
                    serde_json::to_string_pretty(&canonicalize_json(rv)).map_err(|_| LIMIT)?;
                (l_pretty, r_pretty, true)
            }
            _ => (
                normalize_newlines(left_raw),
                normalize_newlines(right_raw),
                false,
            ),
        };

    let split = |s: &str| {
        if s.is_empty() {
            0
        } else {
            1 + s.bytes().filter(|&b| b == b'\n').count()
        }
    };
    if left_norm.len() + right_norm.len() > MAX_BYTES
        || split(&left_norm).max(split(&right_norm)) > MAX_LINES
    {
        return Err(LIMIT.into());
    }
    fn lines(s: &str) -> Vec<&str> {
        if s.is_empty() {
            vec![]
        } else {
            s.split('\n').collect()
        }
    }
    let a = lines(&left_norm);
    let b = lines(&right_norm);
    let ops = diff_slices(&a, &b).ok_or(LIMIT)?;
    Ok(render(
        &ops,
        &a,
        &b,
        can_semantic_json,
        semantic_json_applied,
    ))
}

// Myers' furthest-reaching diagonals. Store only the active diagonals for
// reconstruction; cap both the trace and the number of comparisons.
fn sparse_diff<T: Eq>(a: &[T], b: &[T], offset: usize) -> Option<Vec<RawOp>> {
    let mut trace: Vec<Vec<usize>> = vec![];
    let mut budget = 4_000_000usize;
    for d in 0..=1024usize {
        let mut row = Vec::with_capacity(d + 1);
        for j in 0..=d {
            let mut x = if d == 0 {
                0
            } else {
                let prev = &trace[d - 1];
                if j == 0 || (j < d && prev[j - 1] < prev[j]) {
                    prev[j]
                } else {
                    prev[j - 1] + 1
                }
            };
            let mut y = x + d - 2 * j;
            while x < a.len() && y < b.len() {
                budget = budget.checked_sub(1)?;
                if a[x] != b[y] {
                    break;
                }
                x += 1;
                y += 1;
            }
            row.push(x);
            if x == a.len() && y == b.len() {
                let mut rev = Vec::with_capacity(x.max(y));
                let mut k = j;
                for depth in (1..=d).rev() {
                    let prev = &trace[depth - 1];
                    let insert = k == 0 || (k < depth && prev[k - 1] < prev[k]);
                    if !insert {
                        k -= 1;
                    }
                    let stop = prev[k] + usize::from(!insert);
                    while x > stop {
                        x -= 1;
                        y -= 1;
                        rev.push(RawOp::Equal(offset + x, offset + y));
                    }
                    if insert {
                        y -= 1;
                        rev.push(RawOp::Added(offset + y));
                    } else {
                        x -= 1;
                        rev.push(RawOp::Removed(offset + x));
                    }
                }
                for i in (0..x).rev() {
                    rev.push(RawOp::Equal(offset + i, offset + i));
                }
                rev.reverse();
                return Some(rev);
            }
        }
        trace.push(row);
    }
    None
}

fn diff_slices<T: Eq + std::hash::Hash>(left: &[T], right: &[T]) -> Option<Vec<RawOp>> {
    let mut prefix = 0usize;
    let min_len = left.len().min(right.len());
    while prefix < min_len && left[prefix] == right[prefix] {
        prefix += 1;
    }

    let mut suffix = 0usize;
    while suffix < (min_len - prefix)
        && left[left.len() - 1 - suffix] == right[right.len() - 1 - suffix]
    {
        suffix += 1;
    }

    let mut ops = Vec::with_capacity(left.len().max(right.len()) + 8);
    for i in 0..prefix {
        ops.push(RawOp::Equal(i, i));
    }

    let mid_l = &left[prefix..left.len() - suffix];
    let mid_r = &right[prefix..right.len() - suffix];
    let m = mid_l.len();
    let n = mid_r.len();

    if m == 0 {
        for j in 0..n {
            ops.push(RawOp::Added(prefix + j));
        }
    } else if n == 0 {
        for i in 0..m {
            ops.push(RawOp::Removed(prefix + i));
        }
    } else if m.saturating_mul(n) <= MAX_LCS_CELLS {
        let cols = n + 1;
        let mut dp = vec![0u32; (m + 1) * cols];
        for i in (0..m).rev() {
            for j in (0..n).rev() {
                dp[i * cols + j] = if mid_l[i] == mid_r[j] {
                    dp[(i + 1) * cols + (j + 1)] + 1
                } else {
                    dp[(i + 1) * cols + j].max(dp[i * cols + (j + 1)])
                };
            }
        }
        let mut i = 0usize;
        let mut j = 0usize;
        while i < m && j < n {
            if mid_l[i] == mid_r[j] {
                ops.push(RawOp::Equal(prefix + i, prefix + j));
                i += 1;
                j += 1;
            } else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
                ops.push(RawOp::Removed(prefix + i));
                i += 1;
            } else {
                ops.push(RawOp::Added(prefix + j));
                j += 1;
            }
        }
        while i < m {
            ops.push(RawOp::Removed(prefix + i));
            i += 1;
        }
        while j < n {
            ops.push(RawOp::Added(prefix + j));
            j += 1;
        }
    } else if let Some(changes) = sparse_diff(mid_l, mid_r, prefix) {
        ops.extend(changes);
    } else {
        let keys: std::collections::HashSet<_> = mid_l.iter().collect();
        if mid_r.iter().any(|item| keys.contains(item)) {
            return None;
        }
        // Disjoint inputs really are a full replacement.
        for i in 0..m {
            ops.push(RawOp::Removed(prefix + i));
        }
        for j in 0..n {
            ops.push(RawOp::Added(prefix + j));
        }
    }

    let tail_l_start = left.len() - suffix;
    let tail_r_start = right.len() - suffix;
    for k in 0..suffix {
        ops.push(RawOp::Equal(tail_l_start + k, tail_r_start + k));
    }

    Some(ops)
}

fn enrich_inline_highlights(lines: &mut [DiffLine]) {
    // Bound rich text runs as well as lines. Once spent, keep whole-line markers.
    let mut remaining_spans = 8192usize;
    let mut i = 0usize;
    while i < lines.len() {
        if lines[i].kind != "removed" {
            i += 1;
            continue;
        }
        let rem_start = i;
        while i < lines.len() && lines[i].kind == "removed" {
            i += 1;
        }
        let rem_end = i;
        let add_start = i;
        while i < lines.len() && lines[i].kind == "added" {
            i += 1;
        }
        let add_end = i;

        let rem_len = rem_end - rem_start;
        let add_len = add_end - add_start;
        if rem_len == 0 || add_len == 0 || rem_len > MAX_PAIRED_BLOCK || add_len > MAX_PAIRED_BLOCK
        {
            continue;
        }

        let pairs = rem_len.min(add_len);
        for offset in 0..pairs {
            let (left_spans, right_spans) = compute_inline_pair(
                &lines[rem_start + offset].text,
                &lines[add_start + offset].text,
            );
            let needed =
                left_spans.as_ref().map_or(0, Vec::len) + right_spans.as_ref().map_or(0, Vec::len);
            if needed > remaining_spans {
                return;
            }
            remaining_spans -= needed;
            if let Some(ls) = left_spans {
                lines[rem_start + offset].spans = ls;
            }
            if let Some(rs) = right_spans {
                lines[add_start + offset].spans = rs;
            }
        }
    }
}

fn tokenize_inline(line: &str) -> Vec<&str> {
    let mut tokens = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in line.char_indices() {
        let is_ascii_word = ch.is_ascii_alphanumeric() || ch == '_';
        if is_ascii_word {
            if start.is_none() {
                start = Some(idx);
            }
        } else {
            if let Some(s) = start.take() {
                tokens.push(&line[s..idx]);
            }
            tokens.push(&line[idx..idx + ch.len_utf8()]);
        }
    }
    if let Some(s) = start {
        tokens.push(&line[s..]);
    }
    tokens
}

fn compute_inline_pair(left: &str, right: &str) -> (Option<Vec<DiffSpan>>, Option<Vec<DiffSpan>>) {
    if left.is_empty() || right.is_empty() || left.len().max(right.len()) > 4 * MAX_INLINE_CHARS {
        return (None, None);
    }
    let l_tokens = tokenize_inline(left);
    let r_tokens = tokenize_inline(right);
    if l_tokens.is_empty()
        || r_tokens.is_empty()
        || l_tokens.len() > MAX_INLINE_CHARS
        || r_tokens.len() > MAX_INLINE_CHARS
    {
        return (None, None);
    }

    let Some(ops) = diff_slices(&l_tokens, &r_tokens) else {
        return (None, None);
    };
    let equal_chars: usize = ops
        .iter()
        .filter_map(|op| match op {
            RawOp::Equal(li, _) => Some(l_tokens[*li].chars().count()),
            _ => None,
        })
        .sum();
    let max_chars = left.chars().count().max(right.chars().count());
    // Skip inline highlight when two lines share < 25% characters to avoid noisy confetti.
    if equal_chars * 4 < max_chars {
        return (None, None);
    }

    let mut left_spans: Vec<DiffSpan> = Vec::new();
    let mut right_spans: Vec<DiffSpan> = Vec::new();

    for op in ops {
        match op {
            RawOp::Equal(li, ri) => {
                push_span_str(&mut left_spans, l_tokens[li], false);
                push_span_str(&mut right_spans, r_tokens[ri], false);
            }
            RawOp::Removed(li) => {
                push_span_str(&mut left_spans, l_tokens[li], true);
            }
            RawOp::Added(ri) => {
                push_span_str(&mut right_spans, r_tokens[ri], true);
            }
        }
    }

    (Some(left_spans), Some(right_spans))
}

fn push_span_str(spans: &mut Vec<DiffSpan>, piece: &str, changed: bool) {
    if let Some(last) = spans.last_mut() {
        if last.changed == changed {
            last.text.push_str(piece);
            return;
        }
    }
    spans.push(DiffSpan {
        text: piece.to_string(),
        changed,
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semantic_json_ignores_key_order_and_whitespace() {
        let a = r#"{"b":2,"a":{"y":true,"x":1}}"#;
        let b = "{\n  \"a\": {\n    \"x\": 1,\n    \"y\": true\n  },\n  \"b\": 2\n}";

        let semantic = diff_texts(a, b, true).unwrap();
        assert!(semantic.can_semantic_json);
        assert!(semantic.semantic_json_applied);
        assert!(semantic.identical);
        assert_eq!(semantic.added_lines, 0);
        assert_eq!(semantic.removed_lines, 0);

        let raw = diff_texts(a, b, false).unwrap();
        assert!(raw.can_semantic_json);
        assert!(!raw.semantic_json_applied);
        assert!(!raw.identical);
    }

    #[test]
    fn semantic_json_highlights_only_changed_value() {
        let a = r#"{"user":"alice","role":"viewer"}"#;
        let b = r#"{"role":"admin","user":"alice"}"#;

        let res = diff_texts(a, b, true).unwrap();
        assert!(!res.identical);
        assert_eq!(res.removed_lines, 1);
        assert_eq!(res.added_lines, 1);
        let removed = res.lines.iter().find(|l| l.kind == "removed").unwrap();
        let added = res.lines.iter().find(|l| l.kind == "added").unwrap();
        assert!(removed
            .spans
            .iter()
            .any(|s| s.changed && s.text.contains("viewer")));
        assert!(added
            .spans
            .iter()
            .any(|s| s.changed && s.text.contains("admin")));
        let patch = diff_patch(a, b, true).unwrap();
        assert!(
            patch.contains("-\"role\": \"viewer\",") || patch.contains("-  \"role\": \"viewer\",")
        );
    }

    #[test]
    fn plain_text_diff_normalizes_crlf_and_counts_lines() {
        let left = "line1\r\nold_val = 10\r\nline3";
        let right = "line1\nnew_val = 20\nline3\nline4";
        let res = diff_texts(left, right, true).unwrap();
        assert!(!res.can_semantic_json);
        assert!(!res.semantic_json_applied);
        assert_eq!(res.unchanged_lines, 2);
        assert_eq!(res.removed_lines, 1);
        assert_eq!(res.added_lines, 2);
    }

    #[test]
    fn sparse_changes_survive_threshold_and_context_folding() {
        for n in [500, 501, 1201, 25_000] {
            let middle = "same\n".repeat(n - 2);
            let a = format!("old\n{middle}old");
            let b = format!("new\n{middle}new");
            let res = diff_texts(&a, &b, false).unwrap();
            assert_eq!(
                (res.removed_lines, res.added_lines, res.unchanged_lines),
                (2, 2, n - 2)
            );
            assert!(!res.truncated);
            assert_eq!(res.lines.last().unwrap().right_line, Some(n));
            if n > 1200 {
                assert!(res.lines.len() < 15);
            }
            assert_eq!(diff_patch(&a, &b, false).unwrap().lines().count(), n + 2);
        }
        let a = "same\n".repeat(1200);
        let res = diff_texts(&format!("{a}before"), &format!("{a}after"), false).unwrap();
        assert_eq!(res.lines.last().unwrap().text, "after");
        assert!(res.lines.iter().all(|l| l.spans.is_empty()));
    }

    #[test]
    fn sparse_script_matches_lcs_for_repeated_and_asymmetric_inputs() {
        for i in 0..64u8 {
            for j in 0..64u8 {
                let seq = |n: u8| (0..n % 7).map(|k| (n >> k) & 1).collect::<Vec<_>>();
                let (a, b) = (seq(i), seq(j));
                let ops = sparse_diff(&a, &b, 0).unwrap();
                assert_eq!(ops.len(), diff_slices(&a, &b).unwrap().len());
                let (mut x, mut y) = (0, 0);
                for op in ops {
                    match op {
                        RawOp::Equal(l, r) => {
                            assert_eq!((l, r), (x, y));
                            assert_eq!(a[l], b[r]);
                            x += 1;
                            y += 1;
                        }
                        RawOp::Added(r) => {
                            assert_eq!(r, y);
                            y += 1;
                        }
                        RawOp::Removed(l) => {
                            assert_eq!(l, x);
                            x += 1;
                        }
                    }
                }
                assert_eq!((x, y), (a.len(), b.len()));
            }
        }
    }

    #[test]
    fn preview_budget_does_not_limit_export_or_claim_equality() {
        let a = "x\n".repeat(1300);
        let r = diff_texts(&a, "", false).unwrap();
        assert!(r.truncated);
        assert_eq!(r.lines.len(), MAX_PREVIEW_LINES);
        assert_eq!(diff_patch(&a, "", false).unwrap().lines().count(), 1301);
        assert!(diff_texts(&"x".repeat(MAX_BYTES + 1), "", false).is_err());
        assert!(diff_texts(&"\n".repeat(MAX_LINES), "", false).is_err());
    }

    #[test]
    fn semantic_diff_does_not_round_numbers() {
        let duplicate = diff_texts(r#"{"x":1,"x":2}"#, r#"{"x":2}"#, true).unwrap();
        assert!(!duplicate.identical && !duplicate.semantic_json_applied);
        for n in ["1844674407370955161", "1.0000000000000000"] {
            let a = format!("{{\"id\":{n}6}}");
            let b = format!("{{\"id\":{n}7}}");
            assert!(!diff_texts(&a, &b, true).unwrap().identical);
            assert!(diff_patch(&a, &b, true).unwrap().contains(&format!("{n}7")));
        }
    }
}
