use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use image::{imageops::FilterType, DynamicImage, ImageFormat, RgbaImage};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

const DEFAULT_MAX_UNPINNED_ITEMS: u32 = 500;
const DEFAULT_RETENTION_DAYS: u32 = 30;
const THUMBNAIL_MAX_DIM: u32 = 220;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClipKind {
    Text,
    Image,
}

impl ClipKind {
    fn from_str(s: &str) -> Self {
        match s {
            "image" => ClipKind::Image,
            _ => ClipKind::Text,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClipItem {
    pub id: i64,
    pub kind: ClipKind,
    pub content: String,
    pub image_path: Option<String>,
    pub thumbnail_data_url: Option<String>,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
    pub pinned: bool,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct ClipQuery {
    pub query: Option<String>,
    /// "all" | "text" | "image" | "pinned"
    pub filter: Option<String>,
    pub limit: Option<u32>,
}

pub struct ClipboardStore {
    conn: Connection,
    images_dir: PathBuf,
    max_unpinned_items: u32,
    retention_days: u32,
}

impl ClipboardStore {
    pub fn open(data_dir: &Path) -> Result<Self, String> {
        fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {e}"))?;
        let images_dir = data_dir.join("clipboard_images");
        fs::create_dir_all(&images_dir)
            .map_err(|e| format!("Failed to create images dir: {e}"))?;

        let db_path = data_dir.join("clipboard.db");
        let conn = Connection::open(&db_path).map_err(|e| format!("Failed to open db: {e}"))?;

        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS clipboard_items (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                kind TEXT NOT NULL,
                content TEXT NOT NULL,
                content_hash TEXT NOT NULL UNIQUE,
                image_path TEXT,
                thumbnail_path TEXT,
                image_width INTEGER,
                image_height INTEGER,
                pinned INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_clip_updated ON clipboard_items(updated_at DESC);
            CREATE INDEX IF NOT EXISTS idx_clip_kind_updated ON clipboard_items(kind, updated_at DESC);
            ",
        )
        .map_err(|e| format!("Failed to initialize clipboard schema: {e}"))?;

        Ok(Self {
            conn,
            images_dir,
            max_unpinned_items: DEFAULT_MAX_UNPINNED_ITEMS,
            retention_days: DEFAULT_RETENTION_DAYS,
        })
    }

    pub fn set_retention(&mut self, max_items: u32, retention_days: u32) -> Result<usize, String> {
        self.max_unpinned_items = max_items;
        self.retention_days = retention_days;
        self.prune_old_unpinned()
    }

    pub fn latest_hash(&self) -> Result<Option<String>, String> {
        let mut stmt = self
            .conn
            .prepare("SELECT content_hash FROM clipboard_items ORDER BY updated_at DESC LIMIT 1")
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query([]).map_err(|e| e.to_string())?;
        if let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let hash: String = row.get(0).map_err(|e| e.to_string())?;
            Ok(Some(hash))
        } else {
            Ok(None)
        }
    }

    pub fn upsert_text(&mut self, text: &str) -> Result<(i64, String), String> {
        let hash = hash_text(text);
        let now = now_millis();

        self.conn
            .execute(
                "
                INSERT INTO clipboard_items (kind, content, content_hash, created_at, updated_at)
                VALUES ('text', ?1, ?2, ?3, ?3)
                ON CONFLICT(content_hash) DO UPDATE SET updated_at = excluded.updated_at
                ",
                params![text, &hash, now],
            )
            .map_err(|e| format!("Failed to upsert text item: {e}"))?;

        let id: i64 = self
            .conn
            .query_row(
                "SELECT id FROM clipboard_items WHERE content_hash = ?1",
                params![&hash],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;

        self.prune_old_unpinned()?;
        Ok((id, hash))
    }

    pub fn upsert_image(
        &mut self,
        width: u32,
        height: u32,
        rgba: &[u8],
    ) -> Result<(i64, String), String> {
        let hash = hash_image(width, height, rgba);
        let now = now_millis();

        let existing_id: Option<i64> = self
            .conn
            .query_row(
                "SELECT id FROM clipboard_items WHERE content_hash = ?1",
                params![&hash],
                |r| r.get(0),
            )
            .ok();

        if let Some(id) = existing_id {
            self.conn
                .execute(
                    "UPDATE clipboard_items SET updated_at = ?1 WHERE id = ?2",
                    params![now, id],
                )
                .map_err(|e| e.to_string())?;
            return Ok((id, hash));
        }

        let img = RgbaImage::from_raw(width, height, rgba.to_vec())
            .ok_or_else(|| "Invalid RGBA image buffer dimensions".to_string())?;
        let dynamic = DynamicImage::ImageRgba8(img);

        let full_path = self.images_dir.join(format!("{hash}.png"));
        let thumb_path = self.images_dir.join(format!("{hash}_thumb.png"));

        if !full_path.exists() {
            dynamic
                .save_with_format(&full_path, ImageFormat::Png)
                .map_err(|e| format!("Failed to save clipboard image: {e}"))?;
        }

        if !thumb_path.exists() {
            let thumb = if width > THUMBNAIL_MAX_DIM || height > THUMBNAIL_MAX_DIM {
                dynamic.resize(THUMBNAIL_MAX_DIM, THUMBNAIL_MAX_DIM, FilterType::Triangle)
            } else {
                dynamic
            };
            thumb
                .save_with_format(&thumb_path, ImageFormat::Png)
                .map_err(|e| format!("Failed to save clipboard thumbnail: {e}"))?;
        }

        let label = format!("图片 {width} × {height}");
        let full_path_str = full_path.to_string_lossy().to_string();
        let thumb_path_str = thumb_path.to_string_lossy().to_string();

        self.conn
            .execute(
                "
                INSERT INTO clipboard_items
                    (kind, content, content_hash, image_path, thumbnail_path, image_width, image_height, created_at, updated_at)
                VALUES ('image', ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7)
                ON CONFLICT(content_hash) DO UPDATE SET updated_at = excluded.updated_at
                ",
                params![
                    label,
                    &hash,
                    full_path_str,
                    thumb_path_str,
                    width as i64,
                    height as i64,
                    now
                ],
            )
            .map_err(|e| format!("Failed to insert image item: {e}"))?;

        let id: i64 = self
            .conn
            .query_row(
                "SELECT id FROM clipboard_items WHERE content_hash = ?1",
                params![&hash],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;

        self.prune_old_unpinned()?;
        Ok((id, hash))
    }

    pub fn list(&self, req: &ClipQuery) -> Result<Vec<ClipItem>, String> {
        let limit = req.limit.unwrap_or(60).clamp(1, 200) as i64;
        let filter = req.filter.as_deref().unwrap_or("all");
        let query_text = req
            .query
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut sql = String::from(
            "SELECT id, kind, content, image_path, thumbnail_path, image_width, image_height, pinned, created_at, updated_at
             FROM clipboard_items WHERE 1=1",
        );
        let mut owned_like: Option<String> = None;

        match filter {
            "text" => sql.push_str(" AND kind = 'text'"),
            "image" => sql.push_str(" AND kind = 'image'"),
            "pinned" => sql.push_str(" AND pinned = 1"),
            _ => {}
        }

        if let Some(q) = query_text {
            sql.push_str(" AND content LIKE ?1 ESCAPE '\\'");
            owned_like = Some(format!("%{}%", escape_like(q)));
        }

        // Always order newest first so ArrowDown from search selects the latest item.
        sql.push_str(" ORDER BY updated_at DESC LIMIT ");
        sql.push_str(&limit.to_string());

        let mut stmt = self.conn.prepare(&sql).map_err(|e| e.to_string())?;

        let map_row = |row: &rusqlite::Row<'_>| -> rusqlite::Result<ClipItem> {
            let kind_str: String = row.get(1)?;
            let image_path: Option<String> = row.get(3)?;
            let thumb_path: Option<String> = row.get(4)?;
            let width: Option<i64> = row.get(5)?;
            let height: Option<i64> = row.get(6)?;
            let pinned_int: i64 = row.get(7)?;

            let thumbnail_data_url = thumb_path
                .as_deref()
                .and_then(read_png_as_data_url)
                .or_else(|| {
                    if kind_str == "image" {
                        image_path.as_deref().and_then(read_png_as_data_url)
                    } else {
                        None
                    }
                });

            Ok(ClipItem {
                id: row.get(0)?,
                kind: ClipKind::from_str(&kind_str),
                content: row.get(2)?,
                image_path,
                thumbnail_data_url,
                image_width: width.map(|v| v as u32),
                image_height: height.map(|v| v as u32),
                pinned: pinned_int != 0,
                created_at: row.get(8)?,
                updated_at: row.get(9)?,
            })
        };

        let items = if let Some(pattern) = owned_like {
            stmt.query_map(params![pattern], map_row)
                .map_err(|e| e.to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?
        } else {
            stmt.query_map([], map_row)
                .map_err(|e| e.to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?
        };

        Ok(items)
    }

    pub fn get_by_id(&self, id: i64) -> Result<Option<(ClipItem, String)>, String> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id, kind, content, content_hash, image_path, thumbnail_path, image_width, image_height, pinned, created_at, updated_at
                 FROM clipboard_items WHERE id = ?1",
            )
            .map_err(|e| e.to_string())?;

        let mut rows = stmt.query(params![id]).map_err(|e| e.to_string())?;
        if let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let kind_str: String = row.get(1).map_err(|e| e.to_string())?;
            let hash: String = row.get(3).map_err(|e| e.to_string())?;
            let image_path: Option<String> = row.get(4).map_err(|e| e.to_string())?;
            let width: Option<i64> = row.get(6).map_err(|e| e.to_string())?;
            let height: Option<i64> = row.get(7).map_err(|e| e.to_string())?;
            let pinned_int: i64 = row.get(8).map_err(|e| e.to_string())?;

            Ok(Some((
                ClipItem {
                    id: row.get(0).map_err(|e| e.to_string())?,
                    kind: ClipKind::from_str(&kind_str),
                    content: row.get(2).map_err(|e| e.to_string())?,
                    image_path,
                    thumbnail_data_url: None,
                    image_width: width.map(|v| v as u32),
                    image_height: height.map(|v| v as u32),
                    pinned: pinned_int != 0,
                    created_at: row.get(9).map_err(|e| e.to_string())?,
                    updated_at: row.get(10).map_err(|e| e.to_string())?,
                },
                hash,
            )))
        } else {
            Ok(None)
        }
    }

    pub fn touch_item(&mut self, id: i64) -> Result<(), String> {
        let now = now_millis();
        self.conn
            .execute(
                "UPDATE clipboard_items SET updated_at = ?1 WHERE id = ?2",
                params![now, id],
            )
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn toggle_pin(&mut self, id: i64) -> Result<bool, String> {
        self.conn
            .execute(
                "UPDATE clipboard_items SET pinned = CASE WHEN pinned = 0 THEN 1 ELSE 0 END WHERE id = ?1",
                params![id],
            )
            .map_err(|e| e.to_string())?;

        let pinned: i64 = self
            .conn
            .query_row(
                "SELECT pinned FROM clipboard_items WHERE id = ?1",
                params![id],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        Ok(pinned != 0)
    }

    pub fn delete(&mut self, id: i64) -> Result<(), String> {
        let paths: Option<(Option<String>, Option<String>)> = self
            .conn
            .query_row(
                "SELECT image_path, thumbnail_path FROM clipboard_items WHERE id = ?1",
                params![id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .ok();

        self.conn
            .execute("DELETE FROM clipboard_items WHERE id = ?1", params![id])
            .map_err(|e| e.to_string())?;

        if let Some((img, thumb)) = paths {
            remove_file_if_exists(img);
            remove_file_if_exists(thumb);
        }
        Ok(())
    }

    pub fn clear_unpinned(&mut self) -> Result<(), String> {
        let paths = {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT image_path, thumbnail_path FROM clipboard_items WHERE pinned = 0",
                )
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| {
                    Ok((r.get::<_, Option<String>>(0)?, r.get::<_, Option<String>>(1)?))
                })
                .map_err(|e| e.to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?;
            rows
        };

        self.conn
            .execute("DELETE FROM clipboard_items WHERE pinned = 0", [])
            .map_err(|e| e.to_string())?;

        for (img, thumb) in paths {
            remove_file_if_exists(img);
            remove_file_if_exists(thumb);
        }
        Ok(())
    }

    fn prune_old_unpinned(&mut self) -> Result<usize, String> {
        let mut stale: Vec<(i64, Option<String>, Option<String>)> = Vec::new();

        // 1. Time-based retention pruning (when retention_days > 0). Pinned items are exempt.
        if self.retention_days > 0 {
            let cutoff_ms = now_millis().saturating_sub(i64::from(self.retention_days) * 86_400_000);
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id, image_path, thumbnail_path
                     FROM clipboard_items
                     WHERE pinned = 0 AND updated_at < ?1",
                )
                .map_err(|e| e.to_string())?;
            let expired = stmt
                .query_map(params![cutoff_ms], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?))
                })
                .map_err(|e| e.to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?;
            stale.extend(expired);
        }

        let mut deleted = 0usize;
        for (id, img, thumb) in stale.drain(..) {
            if self
                .conn
                .execute("DELETE FROM clipboard_items WHERE id = ?1", params![id])
                .is_ok()
            {
                deleted += 1;
            }
            remove_file_if_exists(img);
            remove_file_if_exists(thumb);
        }

        // 2. Count-based retention pruning (when max_unpinned_items > 0). Pinned items are exempt.
        if self.max_unpinned_items > 0 {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id, image_path, thumbnail_path
                     FROM clipboard_items
                     WHERE pinned = 0
                     ORDER BY updated_at DESC
                     LIMIT -1 OFFSET ?1",
                )
                .map_err(|e| e.to_string())?;
            let overflow = stmt
                .query_map(params![i64::from(self.max_unpinned_items)], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?))
                })
                .map_err(|e| e.to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?;
            stale.extend(overflow);
        }

        for (id, img, thumb) in stale {
            if self
                .conn
                .execute("DELETE FROM clipboard_items WHERE id = ?1", params![id])
                .is_ok()
            {
                deleted += 1;
            }
            remove_file_if_exists(img);
            remove_file_if_exists(thumb);
        }

        Ok(deleted)
    }
}

pub fn hash_text(text: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"text:");
    hasher.update(text.as_bytes());
    hex_encode(&hasher.finalize())
}

pub fn hash_image(width: u32, height: u32, rgba: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"image:");
    hasher.update(width.to_le_bytes());
    hasher.update(height.to_le_bytes());
    hasher.update(rgba);
    hex_encode(&hasher.finalize())
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn escape_like(input: &str) -> String {
    input
        .replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_")
}

fn read_png_as_data_url(path: &str) -> Option<String> {
    let bytes = fs::read(path).ok()?;
    let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
    Some(format!("data:image/png;base64,{encoded}"))
}

fn remove_file_if_exists(path: Option<String>) {
    if let Some(p) = path {
        let _ = fs::remove_file(p);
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
    use std::thread;
    use std::time::Duration;

    fn temp_store(name: &str) -> (ClipboardStore, PathBuf) {
        let dir = std::env::temp_dir().join(format!("pinclip_test_{name}_{}", now_millis()));
        let store = ClipboardStore::open(&dir).expect("open store");
        (store, dir)
    }

    #[test]
    fn dedups_text_and_orders_newest_first() {
        let (mut store, dir) = temp_store("text_dedup");
        let (id1, _) = store.upsert_text("first clip").unwrap();
        thread::sleep(Duration::from_millis(2));
        let (id2, _) = store.upsert_text("second clip").unwrap();
        thread::sleep(Duration::from_millis(2));
        let (id1_again, _) = store.upsert_text("first clip").unwrap();

        assert_eq!(id1, id1_again);
        assert_ne!(id1, id2);

        let items = store.list(&ClipQuery::default()).unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].content, "first clip");
        assert_eq!(items[1].content, "second clip");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn saves_image_and_thumbnail_and_cleans_up_on_delete() {
        let (mut store, dir) = temp_store("image_store");
        let rgba = vec![255u8; 4 * 4 * 4];
        let (id, _) = store.upsert_image(4, 4, &rgba).unwrap();

        let items = store
            .list(&ClipQuery {
                filter: Some("image".to_string()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].kind, ClipKind::Image);
        assert!(items[0].thumbnail_data_url.as_deref().unwrap_or("").starts_with("data:image/png;base64,"));
        let img_path = items[0].image_path.clone().unwrap();
        assert!(Path::new(&img_path).exists());

        store.delete(id).unwrap();
        assert!(!Path::new(&img_path).exists());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn search_and_pin_filtering() {
        let (mut store, dir) = temp_store("search_pin");
        let (id1, _) = store.upsert_text("hello world").unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_id2, _) = store.upsert_text("rust tauri pinclip").unwrap();

        let pinned = store.toggle_pin(id1).unwrap();
        assert!(pinned);

        let searched = store
            .list(&ClipQuery {
                query: Some("tauri".to_string()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(searched.len(), 1);
        assert_eq!(searched[0].content, "rust tauri pinclip");

        store.clear_unpinned().unwrap();
        let remaining = store.list(&ClipQuery::default()).unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].id, id1);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn prunes_by_count_and_retention_days_while_preserving_pinned() {
        let (mut store, dir) = temp_store("retention");
        let (pinned_id, _) = store.upsert_text("pinned old").unwrap();
        store.toggle_pin(pinned_id).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (old_id, _) = store.upsert_text("expired unpinned").unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_id2, _) = store.upsert_text("recent 1").unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_id3, _) = store.upsert_text("recent 2").unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_id4, _) = store.upsert_text("recent 3").unwrap();

        // Backdate both pinned_id and old_id by 10 days.
        let ten_days_ago = now_millis() - 10 * 86_400_000;
        store
            .conn
            .execute(
                "UPDATE clipboard_items SET updated_at = ?1 WHERE id IN (?2, ?3)",
                params![ten_days_ago, pinned_id, old_id],
            )
            .unwrap();

        // Retain at most 2 unpinned items and at most 7 days.
        let deleted = store.set_retention(2, 7).unwrap();
        assert_eq!(deleted, 2); // old_id (expired) + recent 1 (overflow)

        let remaining = store.list(&ClipQuery::default()).unwrap();
        let contents: Vec<&str> = remaining.iter().map(|i| i.content.as_str()).collect();
        assert_eq!(contents.len(), 3);
        assert!(contents.contains(&"pinned old"));
        assert!(contents.contains(&"recent 2"));
        assert!(contents.contains(&"recent 3"));

        let _ = fs::remove_dir_all(dir);
    }
}
