//! Persistent history of text translations.
//!
//! Stored in the shared `clipboard.db` (WAL) next to clipboard items so there is
//! no extra database file to manage. Only successful text translations are recorded;
//! OCR / image translations are intentionally excluded.

use std::path::Path;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};

/// Upper bound of retained history entries; oldest rows are trimmed after each insert.
pub const MAX_HISTORY_ITEMS: i64 = 200;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TranslateHistoryItem {
    pub id: i64,
    pub source_text: String,
    pub translated_text: String,
    pub source_lang: Option<String>,
    pub target_lang: String,
    pub provider_id: String,
    pub created_at: i64,
    #[serde(default)]
    pub starred: bool,
}

pub struct TranslateHistoryStore {
    conn: Mutex<Connection>,
    max_items: i64,
}

impl TranslateHistoryStore {
    pub fn open(data_dir: &Path) -> Result<Self, String> {
        let db_path = data_dir.join("clipboard.db");
        let conn =
            Connection::open(&db_path).map_err(|e| format!("Failed to open history db: {e}"))?;
        // The clipboard watcher writes to the same database; wait briefly instead of failing.
        conn.busy_timeout(Duration::from_secs(3))
            .map_err(|e| format!("Failed to configure history db: {e}"))?;
        conn.execute_batch(
            "
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS translate_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                source_text TEXT NOT NULL,
                translated_text TEXT NOT NULL,
                source_lang TEXT,
                target_lang TEXT NOT NULL,
                provider_id TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                starred INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_translate_history_created
                ON translate_history(created_at DESC, id DESC);
            ",
        )
        .map_err(|e| format!("Failed to initialize translate history schema: {e}"))?;

        // Backward-compatible migration for existing databases without `starred`.
        let mut has_starred = false;
        {
            let mut stmt = conn
                .prepare("PRAGMA table_info(translate_history)")
                .map_err(|e| format!("Failed to inspect translate_history columns: {e}"))?;
            let cols = stmt
                .query_map([], |row| row.get::<_, String>(1))
                .map_err(|e| e.to_string())?;
            for name in cols.flatten() {
                if name == "starred" {
                    has_starred = true;
                    break;
                }
            }
        }
        if !has_starred {
            conn.execute(
                "ALTER TABLE translate_history ADD COLUMN starred INTEGER NOT NULL DEFAULT 0",
                [],
            )
            .map_err(|e| format!("Failed to migrate translate_history starred column: {e}"))?;
        }
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_translate_history_starred
                ON translate_history(starred DESC, created_at DESC, id DESC)",
            [],
        )
        .map_err(|e| format!("Failed to create starred index: {e}"))?;

        Ok(Self {
            conn: Mutex::new(conn),
            max_items: MAX_HISTORY_ITEMS,
        })
    }

    /// Records a successful text translation. Re-translating the same source text to the
    /// same target language refreshes the existing entry (preserving its `starred` state
    /// and moving it to the top) instead of creating duplicates.
    /// Returns `(row_id, is_starred)`.
    #[allow(clippy::too_many_arguments)]
    pub fn record(
        &self,
        source_text: &str,
        translated_text: &str,
        source_lang: Option<&str>,
        target_lang: &str,
        provider_id: &str,
        created_at: i64,
    ) -> Result<(i64, bool), String> {
        let conn = self.lock()?;
        let preserved_starred: i64 = conn
            .query_row(
                "SELECT COALESCE(MAX(starred), 0) FROM translate_history
                 WHERE source_text = ?1 AND target_lang = ?2",
                params![source_text, target_lang],
                |r| r.get(0),
            )
            .unwrap_or(0);
        conn.execute(
            "DELETE FROM translate_history WHERE source_text = ?1 AND target_lang = ?2",
            params![source_text, target_lang],
        )
        .map_err(|e| e.to_string())?;
        conn.execute(
            "INSERT INTO translate_history
                (source_text, translated_text, source_lang, target_lang, provider_id, created_at, starred)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                source_text,
                translated_text,
                source_lang,
                target_lang,
                provider_id,
                created_at,
                preserved_starred
            ],
        )
        .map_err(|e| e.to_string())?;
        let inserted_id = conn.last_insert_rowid();
        // Rolling retention applies only to unstarred rows; starred vocabulary entries are exempt.
        conn.execute(
            "DELETE FROM translate_history
             WHERE starred = 0 AND id NOT IN (
                SELECT id FROM translate_history
                WHERE starred = 0
                ORDER BY created_at DESC, id DESC
                LIMIT ?1
             )",
            params![self.max_items],
        )
        .map_err(|e| e.to_string())?;
        Ok((inserted_id, preserved_starred != 0))
    }

    pub fn record_now(
        &self,
        source_text: &str,
        translated_text: &str,
        source_lang: Option<&str>,
        target_lang: &str,
        provider_id: &str,
    ) -> Result<(i64, bool), String> {
        self.record(
            source_text,
            translated_text,
            source_lang,
            target_lang,
            provider_id,
            now_millis(),
        )
    }

    /// Lists history entries newest-first. When `query` is non-empty it is split on
    /// whitespace and every term must match either the source or translated text
    /// (case-insensitive for ASCII, `%`/`_` treated literally).
    pub fn list(
        &self,
        query: Option<&str>,
        limit: Option<u32>,
        starred_only: bool,
    ) -> Result<Vec<TranslateHistoryItem>, String> {
        let hard_cap = if starred_only { 1000 } else { self.max_items + 500 };
        let default_limit = if starred_only { 1000 } else { self.max_items };
        let limit = limit
            .map(i64::from)
            .unwrap_or(default_limit)
            .clamp(1, hard_cap);
        let terms: Vec<String> = query
            .unwrap_or("")
            .split_whitespace()
            .map(str::to_string)
            .collect();

        let mut sql = String::from(
            "SELECT id, source_text, translated_text, source_lang, target_lang,
                    provider_id, created_at, starred
             FROM translate_history WHERE 1=1",
        );
        if starred_only {
            sql.push_str(" AND starred = 1");
        }
        let mut patterns: Vec<String> = Vec::new();
        for term in &terms {
            patterns.push(format!("%{}%", escape_like(term)));
            let idx = patterns.len();
            sql.push_str(&format!(
                " AND (source_text LIKE ?{idx} ESCAPE '\\' OR translated_text LIKE ?{idx} ESCAPE '\\')"
            ));
        }
        sql.push_str(&format!(" ORDER BY created_at DESC, id DESC LIMIT {limit}"));

        let conn = self.lock()?;
        let mut stmt = conn.prepare(&sql).map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(rusqlite::params_from_iter(patterns.iter()), |row| {
                let starred_int: i64 = row.get(7)?;
                Ok(TranslateHistoryItem {
                    id: row.get(0)?,
                    source_text: row.get(1)?,
                    translated_text: row.get(2)?,
                    source_lang: row.get(3)?,
                    target_lang: row.get(4)?,
                    provider_id: row.get(5)?,
                    created_at: row.get(6)?,
                    starred: starred_int != 0,
                })
            })
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    pub fn toggle_star(&self, id: i64) -> Result<bool, String> {
        let conn = self.lock()?;
        let updated = conn
            .execute(
                "UPDATE translate_history
                 SET starred = CASE WHEN starred = 0 THEN 1 ELSE 0 END
                 WHERE id = ?1",
                params![id],
            )
            .map_err(|e| e.to_string())?;
        if updated == 0 {
            return Err("未找到对应的翻译历史记录".to_string());
        }
        let now_starred: i64 = conn
            .query_row(
                "SELECT starred FROM translate_history WHERE id = ?1",
                params![id],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        Ok(now_starred != 0)
    }

    pub fn delete(&self, id: i64) -> Result<(), String> {
        let conn = self.lock()?;
        conn.execute("DELETE FROM translate_history WHERE id = ?1", params![id])
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn clear(&self, keep_starred: bool) -> Result<(), String> {
        let conn = self.lock()?;
        if keep_starred {
            conn.execute("DELETE FROM translate_history WHERE starred = 0", [])
                .map_err(|e| e.to_string())?;
        } else {
            conn.execute("DELETE FROM translate_history", [])
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    /// Exports translation history (or starred-only vocabulary) as `"markdown"` or `"csv"`.
    pub fn export(&self, format: &str, starred_only: bool) -> Result<String, String> {
        let items = self.list(None, Some(1000), starred_only)?;
        match format.trim().to_ascii_lowercase().as_str() {
            "csv" => {
                // Prefix UTF-8 BOM so Excel opens CJK cells cleanly without garbling.
                let mut out = String::from("\u{FEFF}source,translation,source_lang,target_lang,provider,starred\n");
                for item in items {
                    out.push_str(&csv_escape(&item.source_text));
                    out.push(',');
                    out.push_str(&csv_escape(&item.translated_text));
                    out.push(',');
                    out.push_str(&csv_escape(item.source_lang.as_deref().unwrap_or("auto")));
                    out.push(',');
                    out.push_str(&csv_escape(&item.target_lang));
                    out.push(',');
                    out.push_str(&csv_escape(&item.provider_id));
                    out.push(',');
                    out.push_str(if item.starred { "1" } else { "0" });
                    out.push('\n');
                }
                Ok(out)
            }
            _ => {
                let mut out = String::from("| 原文 / Source | 译文 / Translation | 语言 | 引擎 |\n| --- | --- | --- | --- |\n");
                for item in items {
                    let star = if item.starred { "★ " } else { "" };
                    let lang = format!(
                        "{} → {}",
                        item.source_lang.as_deref().unwrap_or("auto"),
                        item.target_lang
                    );
                    out.push_str(&format!(
                        "| {}{} | {} | {} | {} |\n",
                        star,
                        md_escape(&item.source_text),
                        md_escape(&item.translated_text),
                        md_escape(&lang),
                        md_escape(&item.provider_id),
                    ));
                }
                Ok(out)
            }
        }
    }

    fn lock(&self) -> Result<std::sync::MutexGuard<'_, Connection>, String> {
        self.conn
            .lock()
            .map_err(|_| "Translate history lock poisoned".to_string())
    }
}

fn escape_like(input: &str) -> String {
    input
        .replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_")
}

fn md_escape(input: &str) -> String {
    input
        .replace('\r', "")
        .replace('\n', "<br>")
        .replace('|', "\\|")
}

fn csv_escape(input: &str) -> String {
    if input.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", input.replace('"', "\"\""))
    } else {
        input.to_string()
    }
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "pinclip_history_test_{name}_{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }

    #[test]
    fn records_dedupes_orders_and_limits() {
        let dir = temp_dir("basic");
        std::fs::create_dir_all(&dir).unwrap();
        let store = TranslateHistoryStore::open(&dir).unwrap();

        store
            .record("hello", "你好", Some("en"), "zh-CN", "google-free", 1_000)
            .unwrap();
        store
            .record("world", "世界", Some("en"), "zh-CN", "google-free", 2_000)
            .unwrap();
        // Same source + target refreshes and moves to top.
        store
            .record("hello", "你好呀", Some("en"), "zh-CN", "volcengine", 3_000)
            .unwrap();

        let list = store.list(None, None, false).unwrap();
        assert_eq!(list.len(), 2);
        assert_eq!(list[0].source_text, "hello");
        assert_eq!(list[0].translated_text, "你好呀");
        assert_eq!(list[0].provider_id, "volcengine");
        assert_eq!(list[0].created_at, 3_000);
        assert_eq!(list[1].source_text, "world");

        // Different target language is kept as a separate entry.
        store
            .record("hello", "こんにちは", Some("en"), "ja", "google-free", 4_000)
            .unwrap();
        assert_eq!(store.list(None, None, false).unwrap().len(), 3);
        assert_eq!(store.list(None, Some(1), false).unwrap().len(), 1);

        store.delete(list[1].id).unwrap();
        assert_eq!(store.list(None, None, false).unwrap().len(), 2);

        store.clear(false).unwrap();
        assert!(store.list(None, None, false).unwrap().is_empty());

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn trims_to_max_items() {
        let dir = temp_dir("trim");
        std::fs::create_dir_all(&dir).unwrap();
        let store = TranslateHistoryStore::open(&dir).unwrap();

        for i in 0..(MAX_HISTORY_ITEMS + 5) {
            let src = format!("source-{i}");
            store
                .record(&src, "译文", None, "zh-CN", "google-free", i)
                .unwrap();
        }
        let list = store.list(None, None, false).unwrap();
        assert_eq!(list.len() as i64, MAX_HISTORY_ITEMS);
        assert_eq!(
            list[0].source_text,
            format!("source-{}", MAX_HISTORY_ITEMS + 4)
        );
        assert_eq!(list.last().unwrap().source_text, "source-5");

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn star_exempts_from_trim_preserves_on_rerecord_and_exports() {
        let dir = temp_dir("star");
        std::fs::create_dir_all(&dir).unwrap();
        let store = TranslateHistoryStore::open(&dir).unwrap();

        let (id, starred) = store
            .record("ephemeral", "短暂的", Some("en"), "zh-CN", "google-free", 1)
            .unwrap();
        assert!(!starred);
        assert!(store.toggle_star(id).unwrap());

        // Re-translating the same word preserves its starred flag.
        let (_, still_starred) = store
            .record("ephemeral", "瞬息的", Some("en"), "zh-CN", "google-free", 2)
            .unwrap();
        assert!(still_starred);

        // Exceeding MAX_HISTORY_ITEMS never evicts the starred word.
        for i in 0..(MAX_HISTORY_ITEMS + 10) {
            store
                .record(&format!("w-{i}"), "t", Some("en"), "zh-CN", "google-free", 10 + i)
                .unwrap();
        }
        let starred_list = store.list(None, None, true).unwrap();
        assert_eq!(starred_list.len(), 1);
        assert_eq!(starred_list[0].source_text, "ephemeral");

        // Clearing with keep_starred=true removes only unstarred rows.
        store.clear(true).unwrap();
        let remaining = store.list(None, None, false).unwrap();
        assert_eq!(remaining.len(), 1);
        assert!(remaining[0].starred);

        let md = store.export("markdown", true).unwrap();
        assert!(md.contains("★ ephemeral"));
        assert!(md.contains("瞬息的"));
        let csv = store.export("csv", true).unwrap();
        assert!(csv.starts_with('\u{FEFF}'));
        assert!(csv.contains("ephemeral,瞬息的,en,zh-CN,google-free,1"));

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn search_matches_source_or_translation_with_and_terms() {
        let dir = temp_dir("search");
        std::fs::create_dir_all(&dir).unwrap();
        let store = TranslateHistoryStore::open(&dir).unwrap();

        store
            .record("hello world", "你好世界", Some("en"), "zh-CN", "google-free", 1_000)
            .unwrap();
        store
            .record("Rust memory", "内存优化", Some("en"), "zh-CN", "google-free", 2_000)
            .unwrap();
        store
            .record("100% coverage", "全覆盖_测试", Some("en"), "zh-CN", "google-free", 3_000)
            .unwrap();

        let list = |q: &str| store.list(Some(q), None, false).unwrap();

        // Source and translation are both searched, ASCII case-insensitively.
        assert_eq!(list("HELLO").len(), 1);
        assert_eq!(list("hello")[0].source_text, "hello world");
        assert_eq!(list("内存")[0].source_text, "Rust memory");
        assert_eq!(list("你好")[0].source_text, "hello world");

        // Multi-term queries are AND-ed across both columns.
        let both = list("rust 内存");
        assert_eq!(both.len(), 1);
        assert_eq!(both[0].source_text, "Rust memory");
        assert!(list("hello 内存").is_empty());

        // LIKE wildcards in the query are treated literally.
        assert_eq!(list("100%").len(), 1);
        assert_eq!(list("_")
            .len(), 1);
        assert_eq!(list("_")[0].source_text, "100% coverage");

        // Limit clamps and composes with queries; blank queries return all rows.
        assert_eq!(store.list(Some("   "), None, false).unwrap().len(), 3);
        assert_eq!(store.list(Some("e"), Some(1), false).unwrap().len(), 1);
        assert_eq!(store.list(Some("no-such-term"), None, false).unwrap().len(), 0);

        let _ = std::fs::remove_dir_all(dir);
    }
}
