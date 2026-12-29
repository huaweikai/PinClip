use serde::{Deserialize, Serialize};

use crate::translate::ocr::OcrBlock;

/// Minimal OCR text block geometry needed for table reconstruction.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableOcrBlock {
    pub text: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl From<&OcrBlock> for TableOcrBlock {
    fn from(b: &OcrBlock) -> Self {
        Self {
            text: b.text.clone(),
            x: b.x,
            y: b.y,
            width: b.width,
            height: b.height,
        }
    }
}

/// Reconstructed tabular representation ready for clipboard export.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OcrTableResult {
    pub rows: usize,
    pub cols: usize,
    pub tsv: String,
    pub markdown: String,
}

#[derive(Debug, Clone)]
struct CleanBlock {
    text: String,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
}

impl CleanBlock {
    fn cx(&self) -> f64 {
        self.x + self.w * 0.5
    }

    fn cy(&self) -> f64 {
        self.y + self.h * 0.5
    }

    fn right(&self) -> f64 {
        self.x + self.w
    }

    fn bottom(&self) -> f64 {
        self.y + self.h
    }
}

/// Reconstructs rows and columns from normalized OCR text blocks using vertical row clustering
/// and 1D horizontal interval projection, outputting both TSV (Excel/Feishu/Sheets) and Markdown.
pub fn blocks_to_table(raw_blocks: &[TableOcrBlock]) -> OcrTableResult {
    let mut blocks: Vec<CleanBlock> = raw_blocks
        .iter()
        .filter_map(|b| {
            let text = b.text.trim();
            if text.is_empty()
                || !b.x.is_finite()
                || !b.y.is_finite()
                || !b.width.is_finite()
                || !b.height.is_finite()
            {
                return None;
            }
            Some(CleanBlock {
                text: text.to_string(),
                x: b.x,
                y: b.y,
                w: b.width.max(1e-4),
                h: b.height.max(1e-4),
            })
        })
        .collect();

    if blocks.is_empty() {
        return OcrTableResult {
            rows: 0,
            cols: 0,
            tsv: String::new(),
            markdown: String::new(),
        };
    }

    // 1. Cluster blocks into visual rows by vertical overlap / center proximity.
    blocks.sort_by(|a, b| {
        a.cy()
            .total_cmp(&b.cy())
            .then_with(|| a.x.total_cmp(&b.x))
    });

    struct RowCluster {
        blocks: Vec<CleanBlock>,
        top: f64,
        bottom: f64,
        avg_h: f64,
        avg_cy: f64,
    }

    let mut row_clusters: Vec<RowCluster> = Vec::new();
    for blk in blocks {
        let mut joined = false;
        if let Some(last) = row_clusters.last_mut() {
            let overlap = (last.bottom.min(blk.bottom()) - last.top.max(blk.y)).max(0.0);
            let min_h = last.avg_h.min(blk.h);
            let max_h = last.avg_h.max(blk.h);
            if (blk.cy() - last.avg_cy).abs() <= max_h * 0.55 || overlap >= min_h * 0.40 {
                let n = last.blocks.len() as f64;
                last.top = last.top.min(blk.y);
                last.bottom = last.bottom.max(blk.bottom());
                last.avg_h = (last.avg_h * n + blk.h) / (n + 1.0);
                last.avg_cy = (last.avg_cy * n + blk.cy()) / (n + 1.0);
                last.blocks.push(blk.clone());
                joined = true;
            }
        }
        if !joined {
            row_clusters.push(RowCluster {
                top: blk.y,
                bottom: blk.bottom(),
                avg_h: blk.h,
                avg_cy: blk.cy(),
                blocks: vec![blk],
            });
        }
    }

    for row in &mut row_clusters {
        row.blocks.sort_by(|a, b| a.x.total_cmp(&b.x));
    }

    // 2. Discover columns from narrower blocks, then consider wide cells.
    let all_blocks = || row_clusters.iter().flat_map(|r| r.blocks.iter());
    let global_min_x = all_blocks().map(|b| b.x).fold(f64::INFINITY, f64::min);
    let global_max_x = all_blocks()
        .map(|b| b.right())
        .fold(f64::NEG_INFINITY, f64::max);
    let table_span = (global_max_x - global_min_x).max(1e-4);
    let wide_threshold = table_span * 0.65;
    let mut col_intervals = merge_intervals(
        all_blocks()
            .filter(|b| b.w <= wide_threshold)
            .map(column_interval)
            .collect(),
    );
    if col_intervals.is_empty() {
        // A single-column list may contain only wide blocks.
        col_intervals = merge_intervals(all_blocks().map(|b| (b.x, b.right())).collect());
    } else {
        let wide_cells: Vec<_> = row_clusters
            .iter()
            .filter(|row| row.blocks.len() > 1)
            .flat_map(|row| row.blocks.iter())
            .filter(|b| b.w > wide_threshold)
            .map(column_interval)
            // A heading accompanied by a date or note can still span existing columns.
            .filter(|&(left, right)| {
                col_intervals
                    .iter()
                    .filter(|&&(l, r)| left <= r && l <= right)
                    .take(2)
                    .count()
                    < 2
            })
            .collect();
        if !wide_cells.is_empty() {
            col_intervals.extend(wide_cells);
            col_intervals = merge_intervals(col_intervals);
        }
    }

    let col_count = col_intervals.len().max(1);
    let row_count = row_clusters.len();

    // 3. Assign each row's blocks to their best-matching column slot.
    let mut grid: Vec<Vec<String>> = vec![vec![String::new(); col_count]; row_count];
    for (r_idx, row) in row_clusters.iter().enumerate() {
        let mut cell_buckets: Vec<Vec<&CleanBlock>> = vec![Vec::new(); col_count];
        for blk in &row.blocks {
            let col_idx = best_column_index(blk, &col_intervals);
            cell_buckets[col_idx].push(blk);
        }
        for (c_idx, mut bucket) in cell_buckets.into_iter().enumerate() {
            if bucket.is_empty() {
                continue;
            }
            bucket.sort_by(|a, b| a.x.total_cmp(&b.x));
            grid[r_idx][c_idx] = join_cell_fragments(&bucket);
        }
    }

    let tsv = format_tsv(&grid);
    let markdown = format_markdown(&grid, col_count);

    OcrTableResult {
        rows: row_count,
        cols: col_count,
        tsv,
        markdown,
    }
}

fn column_interval(block: &CleanBlock) -> (f64, f64) {
    let inset = (block.w * 0.06).min(0.004);
    let left = block.x + inset;
    (left, (block.right() - inset).max(left + 1e-5))
}

fn merge_intervals(mut intervals: Vec<(f64, f64)>) -> Vec<(f64, f64)> {
    intervals.sort_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1.total_cmp(&b.1)));
    let mut merged: Vec<(f64, f64)> = Vec::new();
    for (left, right) in intervals {
        if let Some(last) = merged.last_mut() {
            if left <= last.1 {
                last.1 = last.1.max(right);
                continue;
            }
        }
        merged.push((left, right));
    }
    merged
}

fn best_column_index(blk: &CleanBlock, cols: &[(f64, f64)]) -> usize {
    let mut best_idx = 0usize;
    let mut best_overlap = -1.0f64;
    let mut best_dist = f64::INFINITY;
    let cx = blk.cx();

    for (idx, &(cl, cr)) in cols.iter().enumerate() {
        let overlap = (blk.right().min(cr) - blk.x.max(cl)).max(0.0);
        let col_cx = (cl + cr) * 0.5;
        let dist = (cx - col_cx).abs();
        if overlap > best_overlap + 1e-9
            || ((overlap - best_overlap).abs() <= 1e-9 && dist < best_dist)
        {
            best_overlap = overlap;
            best_dist = dist;
            best_idx = idx;
        }
    }
    best_idx
}

fn join_cell_fragments(blocks: &[&CleanBlock]) -> String {
    let mut out = String::new();
    for blk in blocks {
        let part = blk.text.trim();
        if part.is_empty() {
            continue;
        }
        if !out.is_empty() {
            let prev_cjk = out.chars().last().is_some_and(is_cjk);
            let next_cjk = part.chars().next().is_some_and(is_cjk);
            if !(prev_cjk && next_cjk) {
                out.push(' ');
            }
        }
        out.push_str(part);
    }
    out
}

fn is_cjk(c: char) -> bool {
    matches!(
        c as u32,
        0x4E00..=0x9FFF
            | 0x3400..=0x4DBF
            | 0x3000..=0x303F
            | 0x3040..=0x30FF
            | 0xAC00..=0xD7AF
            | 0xFF00..=0xFFEF
    )
}

fn sanitize_tsv_cell(cell: &str) -> String {
    cell.replace(['\t', '\r', '\n'], " ")
}

fn sanitize_md_cell(cell: &str) -> String {
    cell.replace(['\t', '\r', '\n'], " ").replace('|', "\\|")
}

fn format_tsv(grid: &[Vec<String>]) -> String {
    grid.iter()
        .map(|row| {
            row.iter()
                .map(|c| sanitize_tsv_cell(c))
                .collect::<Vec<_>>()
                .join("\t")
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn format_markdown(grid: &[Vec<String>], col_count: usize) -> String {
    if grid.is_empty() || col_count == 0 {
        return String::new();
    }
    let mut lines = Vec::with_capacity(grid.len() + 1);
    let format_row = |row: &[String]| -> String {
        let cells: Vec<String> = row.iter().map(|c| sanitize_md_cell(c)).collect();
        format!("| {} |", cells.join(" | "))
    };
    lines.push(format_row(&grid[0]));
    let sep = vec!["---"; col_count].join(" | ");
    lines.push(format!("| {sep} |"));
    for row in grid.iter().skip(1) {
        lines.push(format_row(row));
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn blk(text: &str, x: f64, y: f64, w: f64, h: f64) -> TableOcrBlock {
        TableOcrBlock {
            text: text.to_string(),
            x,
            y,
            width: w,
            height: h,
        }
    }

    #[test]
    fn reconstructs_sparse_3x3_table_to_tsv_and_markdown() {
        let blocks = vec![
            blk("姓名", 0.05, 0.05, 0.12, 0.06),
            blk("部门", 0.35, 0.05, 0.14, 0.06),
            blk("得分", 0.70, 0.05, 0.12, 0.06),
            blk("张三", 0.05, 0.20, 0.10, 0.06),
            // Empty middle cell in row 2
            blk("98", 0.72, 0.20, 0.08, 0.06),
            blk("李四", 0.05, 0.35, 0.10, 0.06),
            blk("研发", 0.36, 0.35, 0.12, 0.06),
            blk("92", 0.72, 0.35, 0.08, 0.06),
        ];

        let table = blocks_to_table(&blocks);
        assert_eq!(table.rows, 3);
        assert_eq!(table.cols, 3);
        assert_eq!(table.tsv, "姓名\t部门\t得分\n张三\t\t98\n李四\t研发\t92");
        assert_eq!(
            table.markdown,
            "| 姓名 | 部门 | 得分 |\n| --- | --- | --- |\n| 张三 |  | 98 |\n| 李四 | 研发 | 92 |"
        );
    }

    #[test]
    fn escapes_pipes_and_tabs_and_joins_same_cell_fragments() {
        let blocks = vec![
            blk("Key", 0.05, 0.05, 0.15, 0.08),
            blk("Expr", 0.45, 0.05, 0.30, 0.08),
            blk("flag", 0.05, 0.25, 0.12, 0.08),
            blk("a | b", 0.45, 0.25, 0.14, 0.08),
            blk("c\td", 0.60, 0.25, 0.12, 0.08),
        ];

        let table = blocks_to_table(&blocks);
        assert_eq!(table.rows, 2);
        assert_eq!(table.cols, 2);
        assert_eq!(table.tsv, "Key\tExpr\nflag\ta | b c d");
        assert_eq!(
            table.markdown,
            "| Key | Expr |\n| --- | --- |\n| flag | a \\| b c d |"
        );
    }

    #[test]
    fn wide_title_does_not_collapse_columns() {
        let mut blocks = vec![
            blk("Q4 Sales Report Summary 2026", 0.05, 0.02, 0.73, 0.07),
            blk("Item", 0.05, 0.20, 0.15, 0.06),
            blk("Qty", 0.45, 0.20, 0.10, 0.06),
            blk("Price", 0.75, 0.20, 0.15, 0.06),
            blk("Apple", 0.05, 0.35, 0.14, 0.06),
            blk("10", 0.46, 0.35, 0.08, 0.06),
            blk("$12", 0.76, 0.35, 0.12, 0.06),
        ];

        let table = blocks_to_table(&blocks);
        assert_eq!(table.rows, 3);
        assert_eq!(table.cols, 3);
        assert!(table.tsv.contains("Item\tQty\tPrice"));
        assert!(table.tsv.contains("Apple\t10\t$12"));

        blocks.push(blk("Draft", 0.82, 0.02, 0.08, 0.07));
        let table = blocks_to_table(&blocks);
        assert_eq!(table.cols, 3);
        assert!(table.tsv.contains("Item\tQty\tPrice"));
    }

    #[test]
    fn wide_cells_with_a_neighbor_remain_a_column() {
        let blocks = vec![
            blk("First long description", 0.05, 0.05, 0.67, 0.06),
            blk("10", 0.80, 0.05, 0.10, 0.06),
            blk("Second long description", 0.05, 0.20, 0.65, 0.06),
            blk("25", 0.81, 0.20, 0.08, 0.06),
        ];

        let table = blocks_to_table(&blocks);
        assert_eq!(table.cols, 2);
        assert_eq!(
            table.tsv,
            "First long description\t10\nSecond long description\t25"
        );
    }

    #[test]
    fn handles_empty_input() {
        let table = blocks_to_table(&[]);
        assert_eq!(table.rows, 0);
        assert_eq!(table.cols, 0);
        assert!(table.tsv.is_empty());
        assert!(table.markdown.is_empty());
    }
}
