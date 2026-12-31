use std::collections::HashMap;
use std::fs;
use std::io::{self, BufWriter};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use image::codecs::png::{CompressionType, FilterType as PngFilter, PngEncoder};
use image::{imageops, ColorType, ImageBuffer, ImageEncoder, Rgba};
use pinyin::ToPinyin;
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
    File,
}

impl ClipKind {
    fn from_str(s: &str) -> Self {
        match s {
            "image" => ClipKind::Image,
            "file" => ClipKind::File,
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
    pub thumbnail_path: Option<String>,
    pub thumbnail_data_url: Option<String>,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
    pub pinned: bool,
    pub created_at: i64,
    pub updated_at: i64,
    /// Pre-computed smart classification: "image" | "color" | "url" | "code" | "text"
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub visual_kind: Option<String>,
    /// Collapsed single-line preview (max 200 chars), computed in Rust.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview_text: Option<String>,
    /// Exact Unicode scalar character count of the full stored content.
    #[serde(default)]
    pub char_count: u32,
    /// Parsed RGBA [0..255] when `visual_kind == "color"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color_rgba: Option<[u8; 4]>,
    /// Extracted host when `visual_kind == "url"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url_host: Option<String>,
    /// True when `summary_only` omitted the full text (>300 chars); UI fetches full content via `clipboard_get_content`.
    #[serde(default)]
    pub content_truncated: bool,
    /// Bundle identifier (macOS) or executable path (Windows) of the app that copied the item.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_app: Option<String>,
    /// Human-readable name of the app that copied the item.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_app_name: Option<String>,
    /// Background-extracted OCR text preview for image items (used for text-to-image search).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ocr_text: Option<String>,
    /// Optional user note / alias and `#tags` for lightweight snippets.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    /// Extracted `#tag` labels from `note`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    /// True when text content contains dynamic placeholders (`{{date}}`, `{{time}}`, `{{datetime}}`, `{{uuid}}`).
    #[serde(default)]
    pub has_placeholders: bool,
    /// File paths when `kind == ClipKind::File`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_paths: Option<Vec<String>>,
}

/// Identity of the application that put an item on the system clipboard.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SourceApp {
    /// Bundle identifier on macOS, executable path on Windows.
    pub id: String,
    /// Display name shown in the clipboard panel.
    pub name: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct ClipQuery {
    pub query: Option<String>,
    /// "all" | "text" | "image" | "pinned"
    pub filter: Option<String>,
    pub limit: Option<u32>,
    /// Native UIs read `thumbnail_path` directly from disk; set true only if base64 is needed.
    #[serde(default)]
    pub include_thumbnail_data_url: bool,
    /// When true, long text items (>300 chars) omit full `content` in list results and include
    /// pre-computed smart metadata (`visual_kind`, `preview_text`, `char_count`, `color_rgba`, `url_host`).
    #[serde(default)]
    pub summary_only: bool,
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
            PRAGMA cache_size = -1024;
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

        ensure_column(&conn, "clipboard_items", "source_app", "TEXT")?;
        ensure_column(&conn, "clipboard_items", "source_app_name", "TEXT")?;
        ensure_column(&conn, "clipboard_items", "pinyin_index", "TEXT")?;
        ensure_column(&conn, "clipboard_items", "ocr_text", "TEXT")?;
        ensure_column(&conn, "clipboard_items", "note", "TEXT")?;
        ensure_column(&conn, "clipboard_items", "is_template", "INTEGER NOT NULL DEFAULT 0")?;
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS idx_clip_source_updated
             ON clipboard_items(source_app, source_app_name, updated_at DESC);",
        )
        .map_err(|e| format!("Failed to initialize clipboard source index: {e}"))?;

        let tx = conn.unchecked_transaction().map_err(|e| e.to_string())?;
        Self::backfill_pinyin_index(&tx)?;
        tx.commit().map_err(|e| e.to_string())?;
        Ok(Self {
            conn,
            images_dir,
            max_unpinned_items: DEFAULT_MAX_UNPINNED_ITEMS,
            retention_days: DEFAULT_RETENTION_DAYS,
        })
    }

    /// Computes `pinyin_index` for rows that have never been indexed (legacy databases and
    /// backups created before the column existed).
    fn backfill_pinyin_index(conn: &Connection) -> Result<(), String> {
        let rows: Vec<(i64, String)> = {
            let mut stmt = conn
                .prepare(
                    "SELECT id, content FROM clipboard_items \
                     WHERE pinyin_index IS NULL AND kind != 'image'",
                )
                .map_err(|e| e.to_string())?;
            let mapped = stmt
                .query_map([], |row| {
                    Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
                })
                .map_err(|e| e.to_string())?;
            mapped
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?
        };
        if rows.is_empty() {
            return Ok(());
        }

        let mut stmt = conn
            .prepare("UPDATE clipboard_items SET pinyin_index = ?1 WHERE id = ?2")
            .map_err(|e| e.to_string())?;
        for (id, content) in &rows {
            stmt.execute(params![build_pinyin_index(content), id])
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    pub fn set_retention(&mut self, max_items: u32, retention_days: u32) -> Result<usize, String> {
        self.configure_retention(max_items, retention_days);
        self.prune_old_unpinned()
    }

    pub(super) fn configure_retention(&mut self, max_items: u32, retention_days: u32) {
        self.max_unpinned_items = max_items;
        self.retention_days = retention_days;
    }

    /// Asks SQLite to release as much cached page memory as possible while idle.
    pub fn shrink_memory(&self) {
        let _ = self.conn.execute_batch("PRAGMA shrink_memory;");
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

    pub fn upsert_text(
        &mut self,
        text: &str,
        source: Option<&SourceApp>,
    ) -> Result<(i64, String), String> {
        let hash = hash_text(text);
        let now = now_millis();
        let source_id = source.map(|s| s.id.as_str());
        let source_name = source.map(|s| s.name.as_str());

        self.conn
            .execute(
                "
                INSERT INTO clipboard_items (kind, content, content_hash, pinyin_index, source_app, source_app_name, created_at, updated_at)
                VALUES ('text', ?1, ?2, ?3, ?4, ?5, ?6, ?6)
                ON CONFLICT(content_hash) DO UPDATE SET
                    updated_at = excluded.updated_at,
                    pinyin_index = excluded.pinyin_index,
                    source_app = COALESCE(excluded.source_app, clipboard_items.source_app),
                    source_app_name = COALESCE(excluded.source_app_name, clipboard_items.source_app_name)
                ",
                params![text, &hash, build_pinyin_index(text), source_id, source_name, now],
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

    /// Inserts or deduplicates a copied file-list clipboard entry (`kind = 'file'`).
    pub fn upsert_files(
        &mut self,
        paths: &[String],
        source: Option<&SourceApp>,
    ) -> Result<(i64, String), String> {
        let cleaned: Vec<String> = paths
            .iter()
            .map(|p| p.trim().to_string())
            .filter(|p| !p.is_empty())
            .take(64)
            .collect();
        if cleaned.is_empty() {
            return Err("Empty file list".to_string());
        }
        let content = cleaned.join("\n");
        let hash = hash_files(&cleaned);
        let now = now_millis();
        let source_id = source.map(|s| s.id.as_str());
        let source_name = source.map(|s| s.name.as_str());
        let basenames: String = cleaned
            .iter()
            .filter_map(|p| path_basename(p))
            .collect::<Vec<_>>()
            .join(" ");
        let pinyin_index = build_pinyin_index(&basenames);

        self.conn
            .execute(
                "
                INSERT INTO clipboard_items (kind, content, content_hash, pinyin_index, source_app, source_app_name, created_at, updated_at)
                VALUES ('file', ?1, ?2, ?3, ?4, ?5, ?6, ?6)
                ON CONFLICT(content_hash) DO UPDATE SET
                    updated_at = excluded.updated_at,
                    pinyin_index = COALESCE(NULLIF(clipboard_items.pinyin_index, ''), excluded.pinyin_index),
                    source_app = COALESCE(excluded.source_app, clipboard_items.source_app),
                    source_app_name = COALESCE(excluded.source_app_name, clipboard_items.source_app_name)
                ",
                params![content, &hash, pinyin_index, source_id, source_name, now],
            )
            .map_err(|e| format!("Failed to upsert file item: {e}"))?;

        let id: i64 = self
            .conn
            .query_row(
                "SELECT id FROM clipboard_items WHERE content_hash = ?1",
                params![&hash],
                |r| r.get(0),
            )
            .map_err(|e| format!("Failed to fetch upserted file id: {e}"))?;

        self.prune_old_unpinned()?;
        Ok((id, hash))
    }

    /// Updates a clipboard item's lightweight snippet metadata (`note` / `#tags`) and optionally
    /// updates `content` for text items, refreshing `pinyin_index` so aliases are searchable by Pinyin.
    pub fn update_snippet(
        &mut self,
        id: i64,
        note: Option<&str>,
        new_content: Option<&str>,
    ) -> Result<ClipItem, String> {
        let (existing, _) = self
            .get_by_id(id)?
            .ok_or_else(|| format!("Clipboard item {id} not found"))?;

        let cleaned_note = note
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(240).collect::<String>());

        let now = now_millis();

        if let Some(raw_new) = new_content {
            if existing.kind == ClipKind::Text {
                let text = raw_new;
                if text.is_empty() {
                    return Err("Snippet content cannot be empty".to_string());
                }
                let new_hash = hash_text(text);
                let clash: Option<i64> = self
                    .conn
                    .query_row(
                        "SELECT id FROM clipboard_items WHERE content_hash = ?1 AND id != ?2",
                        params![&new_hash, id],
                        |r| r.get(0),
                    )
                    .ok();
                if clash.is_some() {
                    return Err("An identical clipboard item already exists".to_string());
                }
                let index_src = match &cleaned_note {
                    Some(n) => format!("{text} {n}"),
                    None => text.to_string(),
                };
                let pinyin = build_pinyin_index(&index_src);
                self.conn
                    .execute(
                        "UPDATE clipboard_items SET content = ?1, content_hash = ?2, note = ?3, pinyin_index = ?4, updated_at = ?5, is_template = ?6 WHERE id = ?7",
                        params![text, new_hash, cleaned_note, pinyin, now, super::snippet::contains_placeholders(text), id],
                    )
                    .map_err(|e| format!("Failed to update snippet content: {e}"))?;
            } else {
                self.update_note_only(id, &existing, cleaned_note.as_deref(), now)?;
            }
        } else {
            self.update_note_only(id, &existing, cleaned_note.as_deref(), now)?;
        }

        let (updated, _) = self
            .get_by_id(id)?
            .ok_or_else(|| format!("Clipboard item {id} not found"))?;
        Ok(updated)
    }

    fn update_note_only(
        &mut self,
        id: i64,
        existing: &ClipItem,
        cleaned_note: Option<&str>,
        now: i64,
    ) -> Result<(), String> {
        let base_text = match existing.kind {
            ClipKind::Image => existing.ocr_text.as_deref().unwrap_or(""),
            ClipKind::File => existing.content.as_str(),
            ClipKind::Text => existing.content.as_str(),
        };
        let index_src = match cleaned_note {
            Some(n) if !base_text.is_empty() => format!("{base_text} {n}"),
            Some(n) => n.to_string(),
            None => base_text.to_string(),
        };
        let pinyin = build_pinyin_index(&index_src);
        self.conn
            .execute(
                "UPDATE clipboard_items SET note = ?1, pinyin_index = ?2, updated_at = ?3 WHERE id = ?4",
                params![cleaned_note, pinyin, now, id],
            )
            .map_err(|e| format!("Failed to update snippet note: {e}"))?;
        Ok(())
    }

    pub fn upsert_image(
        &mut self,
        width: u32,
        height: u32,
        rgba: &[u8],
        source: Option<&SourceApp>,
    ) -> Result<(i64, String), String> {
        let hash = hash_image(width, height, rgba);
        let now = now_millis();
        let source_id = source.map(|s| s.id.as_str());
        let source_name = source.map(|s| s.name.as_str());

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
                    "UPDATE clipboard_items SET updated_at = ?1,
                        source_app = COALESCE(?2, source_app),
                        source_app_name = COALESCE(?3, source_app_name)
                     WHERE id = ?4",
                    params![now, source_id, source_name, id],
                )
                .map_err(|e| e.to_string())?;
            return Ok((id, hash));
        }

        // Borrow `rgba` directly without cloning the full multi-megabyte framebuffer.
        let img_view: ImageBuffer<Rgba<u8>, &[u8]> = ImageBuffer::from_raw(width, height, rgba)
            .ok_or_else(|| "Invalid RGBA image buffer dimensions".to_string())?;

        let full_path = self.images_dir.join(format!("{hash}.png"));
        let thumb_path = self.images_dir.join(format!("{hash}_thumb.png"));

        if !full_path.exists() {
            let file = fs::File::create(&full_path)
                .map_err(|e| format!("Failed to create clipboard image: {e}"))?;
            let writer = BufWriter::new(file);
            let encoder =
                PngEncoder::new_with_quality(writer, CompressionType::Fast, PngFilter::NoFilter);
            encoder
                .write_image(rgba, width, height, ColorType::Rgba8.into())
                .map_err(|e| format!("Failed to save clipboard image: {e}"))?;
        }

        if !thumb_path.exists() {
            if width > THUMBNAIL_MAX_DIM || height > THUMBNAIL_MAX_DIM {
                let (thumb_w, thumb_h) = fit_thumbnail_dims(width, height, THUMBNAIL_MAX_DIM);
                let thumb = imageops::resize(
                    &img_view,
                    thumb_w,
                    thumb_h,
                    imageops::FilterType::Triangle,
                );
                let file = fs::File::create(&thumb_path)
                    .map_err(|e| format!("Failed to create clipboard thumbnail: {e}"))?;
                let writer = BufWriter::new(file);
                let encoder = PngEncoder::new_with_quality(
                    writer,
                    CompressionType::Fast,
                    PngFilter::NoFilter,
                );
                encoder
                    .write_image(thumb.as_raw(), thumb_w, thumb_h, ColorType::Rgba8.into())
                    .map_err(|e| format!("Failed to save clipboard thumbnail: {e}"))?;
            } else if full_path.exists() {
                fs::copy(&full_path, &thumb_path)
                    .map_err(|e| format!("Failed to copy clipboard thumbnail: {e}"))?;
            } else {
                let file = fs::File::create(&thumb_path)
                    .map_err(|e| format!("Failed to create clipboard thumbnail: {e}"))?;
                let writer = BufWriter::new(file);
                let encoder = PngEncoder::new_with_quality(
                    writer,
                    CompressionType::Fast,
                    PngFilter::NoFilter,
                );
                encoder
                    .write_image(rgba, width, height, ColorType::Rgba8.into())
                    .map_err(|e| format!("Failed to save clipboard thumbnail: {e}"))?;
            }
        }

        let label = format!("图片 {width} × {height}");
        let full_path_str = full_path.to_string_lossy().to_string();
        let thumb_path_str = thumb_path.to_string_lossy().to_string();

        self.conn
            .execute(
                "
                INSERT INTO clipboard_items
                    (kind, content, content_hash, image_path, thumbnail_path, image_width, image_height, source_app, source_app_name, created_at, updated_at)
                VALUES ('image', ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?9)
                ON CONFLICT(content_hash) DO UPDATE SET
                    updated_at = excluded.updated_at,
                    source_app = COALESCE(excluded.source_app, clipboard_items.source_app),
                    source_app_name = COALESCE(excluded.source_app_name, clipboard_items.source_app_name)
                ",
                params![
                    label,
                    &hash,
                    full_path_str,
                    thumb_path_str,
                    width as i64,
                    height as i64,
                    source_id,
                    source_name,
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

    /// Writes a consistent snapshot of the database to `dest` (must not exist yet).
    /// Works while the live WAL connection stays open.
    pub fn vacuum_into(&self, dest: &Path) -> Result<(), String> {
        if dest.exists() {
            fs::remove_file(dest).map_err(|e| format!("Failed to replace snapshot file: {e}"))?;
        }
        let dest_str = dest.to_string_lossy().to_string();
        self.conn
            .execute("VACUUM INTO ?1", params![dest_str])
            .map_err(|e| format!("Failed to snapshot clipboard database: {e}"))?;
        Ok(())
    }

    /// Snapshots the database and its image files while the caller holds the store lock.
    pub(super) fn snapshot_for_restore(&self, dir: &Path) -> Result<(), String> {
        self.vacuum_into(&dir.join("clipboard.db"))?;
        let images = dir.join("clipboard_images");
        fs::create_dir(&images).map_err(|e| format!("Failed to create image snapshot: {e}"))?;
        for entry in regular_files(&self.images_dir)? {
            let source = entry.path();
            let target = images.join(entry.file_name());
            // Clipboard images are immutable once their database row is published.
            if fs::hard_link(&source, &target).is_err() {
                fs::copy(&source, &target)
                    .map_err(|e| format!("Failed to snapshot clipboard image: {e}"))?;
            }
        }
        Ok(())
    }

    pub(super) fn restore_with_images(
        &mut self,
        source_db: &Path,
        source_images: &Path,
    ) -> Result<usize, String> {
        let old_images = regular_files(&self.images_dir)?;
        let mut staged = HashMap::new();
        let stamp = crate::unique_stamp();
        let result = (|| {
            for (index, entry) in regular_files(source_images)?.into_iter().enumerate() {
                let name = entry.file_name();
                let name = name.to_str().ok_or("Invalid restored image filename")?;
                let mut source = fs::File::open(entry.path())
                    .map_err(|e| format!("Failed to read restored image: {e}"))?;
                let mut target = self.images_dir.join(name);
                let mut output = match fs::File::create_new(&target) {
                    Ok(file) => Ok(file),
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                        // Use a fresh name so the old database can still read its image.
                        target = self.images_dir.join(format!("restored-{stamp}-{index}.png"));
                        fs::File::create_new(&target)
                    }
                    Err(e) => Err(e),
                }
                .map_err(|e| format!("Failed to stage restored image: {e}"))?;
                staged.insert(name.to_owned(), target);
                io::copy(&mut source, &mut output)
                    .and_then(|_| output.sync_all())
                    .map_err(|e| format!("Failed to write restored image: {e}"))?;
            }
            self.import_database(source_db, Some(&staged))
        })();

        if let Err(error) = result {
            for path in staged.values() {
                let _ = fs::remove_file(path);
            }
            return Err(error);
        }
        for entry in old_images {
            let _ = fs::remove_file(entry.path());
        }
        Ok(staged.len())
    }

    /// Points every stored image path at this data directory's `clipboard_images/` (basename only),
    /// so a database restored on another machine or OS still resolves its images.
    fn rewrite_image_paths(
        conn: &Connection,
        images_dir: &Path,
        staged: Option<&HashMap<String, PathBuf>>,
    ) -> Result<(), String> {
        let rows = {
            let mut stmt = conn
                .prepare("SELECT id, image_path, thumbnail_path FROM clipboard_items WHERE image_path IS NOT NULL OR thumbnail_path IS NOT NULL")
                .map_err(|e| e.to_string())?;
            let mapped = stmt
                .query_map([], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, Option<String>>(2)?,
                    ))
                })
                .map_err(|e| e.to_string())?;
            mapped
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?
        };
        let restore_path = |path: Option<String>| {
            let name = path.as_deref().and_then(path_basename)?;
            let path = match staged {
                Some(files) => files.get(&name)?.clone(),
                None => images_dir.join(name),
            };
            Some(path.to_string_lossy().into_owned())
        };
        let mut update = conn
            .prepare("UPDATE clipboard_items SET image_path = ?1, thumbnail_path = ?2 WHERE id = ?3")
            .map_err(|e| e.to_string())?;
        for (id, image_path, thumbnail_path) in rows {
            update
                .execute(params![restore_path(image_path), restore_path(thumbnail_path), id])
                .map_err(|e| format!("Failed to rewrite restored image paths: {e}"))?;
        }
        Ok(())
    }

    /// Replaces clipboard items (and translation history, when present) with the rows of
    /// another PinClip `clipboard.db` without closing the live connection.
    pub fn import_from_database(&mut self, source_db: &Path) -> Result<(), String> {
        self.import_database(source_db, None)
    }

    fn import_database(
        &mut self,
        source_db: &Path,
        staged: Option<&HashMap<String, PathBuf>>,
    ) -> Result<(), String> {
        let source = source_db.to_string_lossy().to_string();
        self.conn
            .execute("ATTACH DATABASE ?1 AS restored", params![source])
            .map_err(|e| format!("Failed to open restored database: {e}"))?;

        let result = self.import_attached_rows(staged);
        let _ = self.conn.execute("DETACH DATABASE restored", []);
        result
    }

    fn import_attached_rows(
        &mut self,
        staged: Option<&HashMap<String, PathBuf>>,
    ) -> Result<(), String> {
        let has_items: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM restored.sqlite_master WHERE type = 'table' AND name = 'clipboard_items'",
                [],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        if has_items == 0 {
            return Err("Restored database has no clipboard_items table".to_string());
        }

        let source_columns: Vec<String> = {
            let mut stmt = self
                .conn
                .prepare("PRAGMA restored.table_info(clipboard_items)")
                .map_err(|e| e.to_string())?;
            let mapped = stmt
                .query_map([], |r| r.get::<_, String>(1))
                .map_err(|e| e.to_string())?;
            mapped
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?
        };
        let has_col = |name: &str| source_columns.iter().any(|c| c == name);
        let source_app = if has_col("source_app") { "source_app" } else { "NULL" };
        let source_app_name = if has_col("source_app_name") { "source_app_name" } else { "NULL" };
        let pinyin_index = if has_col("pinyin_index") { "pinyin_index" } else { "NULL" };
        let ocr_text = if has_col("ocr_text") { "ocr_text" } else { "NULL" };
        let note = if has_col("note") { "note" } else { "NULL" };
        let is_template = if has_col("is_template") { "is_template" } else { "0" };

        let has_local_history: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'translate_history'",
                [],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        let has_restored_history: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM restored.sqlite_master WHERE type = 'table' AND name = 'translate_history'",
                [],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;

        let tx = self.conn.transaction().map_err(|e| e.to_string())?;
        tx.execute("DELETE FROM clipboard_items", [])
            .map_err(|e| e.to_string())?;
        tx.execute(
            &format!(
                "INSERT INTO clipboard_items (id, kind, content, content_hash, pinyin_index, image_path, thumbnail_path, image_width, image_height, pinned, created_at, updated_at, source_app, source_app_name, ocr_text, note, is_template) \
                 SELECT id, kind, content, content_hash, {pinyin_index}, image_path, thumbnail_path, image_width, image_height, pinned, created_at, updated_at, {source_app}, {source_app_name}, {ocr_text}, {note}, {is_template} \
                 FROM restored.clipboard_items"
            ),
            [],
        )
        .map_err(|e| format!("Failed to restore clipboard items: {e}"))?;
        tx.execute(
            "INSERT OR REPLACE INTO sqlite_sequence (name, seq) SELECT 'clipboard_items', COALESCE(MAX(id), 0) FROM clipboard_items",
            [],
        )
        .map_err(|e| format!("Failed to reset clipboard id sequence: {e}"))?;

        if has_local_history > 0 && has_restored_history > 0 {
            let mut has_local_starred = false;
            if let Ok(mut stmt) = tx.prepare("PRAGMA table_info(translate_history)") {
                if let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(1)) {
                    has_local_starred = rows.flatten().any(|c| c == "starred");
                }
            }
            let mut has_restored_starred = false;
            if let Ok(mut stmt) = tx.prepare("PRAGMA restored.table_info(translate_history)") {
                if let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(1)) {
                    has_restored_starred = rows.flatten().any(|c| c == "starred");
                }
            }
            tx.execute("DELETE FROM translate_history", [])
                .map_err(|e| e.to_string())?;
            if has_local_starred {
                let starred_expr = if has_restored_starred {
                    "COALESCE(starred, 0)"
                } else {
                    "0"
                };
                tx.execute(
                    &format!(
                        "INSERT INTO translate_history (id, source_text, translated_text, source_lang, target_lang, provider_id, created_at, starred) \
                         SELECT id, source_text, translated_text, source_lang, target_lang, provider_id, created_at, {starred_expr} FROM restored.translate_history"
                    ),
                    [],
                )
                .map_err(|e| format!("Failed to restore translation history: {e}"))?;
            } else {
                tx.execute(
                    "INSERT INTO translate_history (id, source_text, translated_text, source_lang, target_lang, provider_id, created_at) \
                     SELECT id, source_text, translated_text, source_lang, target_lang, provider_id, created_at FROM restored.translate_history",
                    [],
                )
                .map_err(|e| format!("Failed to restore translation history: {e}"))?;
            }
            tx.execute(
                "INSERT OR REPLACE INTO sqlite_sequence (name, seq) SELECT 'translate_history', COALESCE(MAX(id), 0) FROM translate_history",
                [],
            )
            .map_err(|e| format!("Failed to reset translation history id sequence: {e}"))?;
        }
        Self::backfill_pinyin_index(&tx)?;
        Self::rewrite_image_paths(&tx, &self.images_dir, staged)?;
        tx.commit().map_err(|e| e.to_string())
    }

    pub fn list(&self, req: &ClipQuery) -> Result<Vec<ClipItem>, String> {
        let limit = req.limit.unwrap_or(60).clamp(1, 200) as usize;
        let filter = req.filter.as_deref().unwrap_or("all");
        let include_data_url = req.include_thumbnail_data_url;
        let parsed = parse_search_query(req.query.as_deref().unwrap_or(""));

        let mut sql = String::from(
            "SELECT clipboard_items.id, kind, content, image_path, thumbnail_path, image_width,
                    image_height, pinned, created_at, updated_at, source_app, source_app_name,
                    ocr_text, note, is_template",
        );
        let mut params = Vec::new();
        if parsed.app_terms.is_empty() {
            sql.push_str(" FROM clipboard_items WHERE 1=1");
        } else {
            let apps = self.matching_apps(&parsed.app_terms)?;
            match apps.as_slice() {
                [] => return Ok(Vec::new()),
                [[id, name]] => {
                    sql.push_str(
                        " FROM clipboard_items WHERE source_app IS ?1 AND source_app_name IS ?2",
                    );
                    params.extend([id.clone(), name.clone()]);
                }
                _ => {
                    // Drive the join from the matching identities so each can use the source index.
                    sql.push_str(
                        " FROM json_each(?1) AS app CROSS JOIN clipboard_items
                          WHERE source_app IS json_extract(app.value, '$[0]')
                            AND source_app_name IS json_extract(app.value, '$[1]')",
                    );
                    params.push(Some(
                        serde_json::to_string(&apps).map_err(|e| e.to_string())?,
                    ));
                }
            }
        }

        match filter {
            "text" => sql.push_str(" AND kind = 'text'"),
            "image" => sql.push_str(" AND kind = 'image'"),
            "file" => sql.push_str(" AND kind = 'file'"),
            "pinned" => sql.push_str(" AND pinned = 1"),
            _ => {}
        }
        if parsed.kind_image {
            sql.push_str(" AND kind = 'image'");
        }
        if parsed.kind_text {
            sql.push_str(" AND kind = 'text'");
        }
        if parsed.kind_file {
            sql.push_str(" AND kind = 'file'");
        }
        if parsed.pinned_only {
            sql.push_str(" AND pinned = 1");
        }
        for term in &parsed.like_terms {
            params.push(Some(format!("%{}%", escape_like(term))));
            let idx = params.len();
            sql.push_str(&format!(
                " AND (content LIKE ?{idx} ESCAPE '\\' OR pinyin_index LIKE ?{idx} ESCAPE '\\' OR ocr_text LIKE ?{idx} ESCAPE '\\' OR note LIKE ?{idx} ESCAPE '\\')"
            ));
        }
        for tag in &parsed.tag_terms {
            params.push(Some(format!("%#{}%", escape_like(tag))));
            let idx = params.len();
            sql.push_str(&format!(" AND note LIKE ?{idx} ESCAPE '\\'"));
        }
        let has_post_filter = !parsed.visual_kinds.is_empty();
        sql.push_str(" ORDER BY updated_at DESC, clipboard_items.id");
        if !has_post_filter {
            sql.push_str(&format!(" LIMIT {limit}"));
        }

        let mut stmt = self.conn.prepare(&sql).map_err(|e| e.to_string())?;

        let summary_only = req.summary_only;
        let map_row = |row: &rusqlite::Row<'_>| -> rusqlite::Result<Option<ClipItem>> {
            let source_app: Option<String> = row.get(10)?;
            let source_app_name: Option<String> = row.get(11)?;
            let kind_str: String = row.get(1)?;
            let kind = ClipKind::from_str(&kind_str);
            let raw_content: String = row.get(2)?;
            let meta = classify_clip_content(&kind, &raw_content);
            if !parsed.visual_kinds.is_empty()
                && !parsed.visual_kinds.iter().any(|want| want == meta.visual_kind)
            {
                return Ok(None);
            }

            let image_path: Option<String> = row.get(3)?;
            let thumb_path: Option<String> = row.get(4)?;
            let width: Option<i64> = row.get(5)?;
            let height: Option<i64> = row.get(6)?;
            let pinned_int: i64 = row.get(7)?;

            let thumbnail_data_url = if include_data_url {
                thumb_path
                    .as_deref()
                    .and_then(read_png_as_data_url)
                    .or_else(|| {
                        if kind_str == "image" {
                            image_path.as_deref().and_then(read_png_as_data_url)
                        } else {
                            None
                        }
                    })
            } else {
                None
            };

            let has_placeholders = kind == ClipKind::Text && row.get::<_, bool>(14)?;
            let file_paths = if kind == ClipKind::File {
                Some(parse_file_paths(&raw_content))
            } else {
                None
            };
            let note: Option<String> = row
                .get::<_, Option<String>>(13)?
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let tags = note
                .as_deref()
                .map(super::snippet::extract_tags)
                .unwrap_or_default();
            let (content, content_truncated) = if summary_only && kind == ClipKind::Text && meta.char_count > 300 {
                (meta.preview_text.clone().unwrap_or_default(), true)
            } else {
                (raw_content, false)
            };

            Ok(Some(ClipItem {
                id: row.get(0)?,
                kind,
                content,
                image_path,
                thumbnail_path: thumb_path,
                thumbnail_data_url,
                image_width: width.map(|v| v as u32),
                image_height: height.map(|v| v as u32),
                pinned: pinned_int != 0,
                created_at: row.get(8)?,
                updated_at: row.get(9)?,
                visual_kind: Some(meta.visual_kind.to_string()),
                preview_text: meta.preview_text,
                char_count: meta.char_count,
                color_rgba: meta.color_rgba,
                url_host: meta.url_host,
                content_truncated,
                source_app,
                source_app_name,
                ocr_text: row
                    .get::<_, Option<String>>(12)?
                    .and_then(|raw| compact_ocr_preview(&raw, 240)),
                note,
                tags,
                has_placeholders,
                file_paths,
            }))
        };

        // The SQL cursor already visits newest rows first. Count only accepted
        // rows towards the limit so sparse filters can reach older matches.
        let mut rows = stmt
            .query(rusqlite::params_from_iter(&params))
            .map_err(|e| e.to_string())?;
        let mut items = Vec::new();
        while items.len() < limit {
            let Some(row) = rows.next().map_err(|e| e.to_string())? else {
                break;
            };
            if let Some(item) = map_row(row).map_err(|e| e.to_string())? {
                items.push(item);
            }
        }

        Ok(items)
    }

    fn matching_apps(&self, terms: &[String]) -> Result<Vec<[Option<String>; 2]>, String> {
        // Seek the next distinct ID and name with the source index. An ordinary DISTINCT
        // still visits every history row, even when there are only a few source apps.
        let mut stmt = self
            .conn
            .prepare_cached(
                "WITH RECURSIVE app_ids(id) AS (
                    SELECT min(source_app) FROM clipboard_items
                    UNION ALL
                    SELECT (SELECT min(source_app) FROM clipboard_items WHERE source_app > app_ids.id)
                    FROM app_ids WHERE id IS NOT NULL
                 ), identities(app_id, app_name) AS (
                    SELECT id, (SELECT min(source_app_name) FROM clipboard_items WHERE source_app IS app_ids.id)
                    FROM app_ids
                    UNION ALL
                    SELECT app_id, (SELECT min(source_app_name) FROM clipboard_items
                                    WHERE source_app IS identities.app_id AND source_app_name > identities.app_name)
                    FROM identities WHERE app_name IS NOT NULL
                 )
                 SELECT app_id, app_name FROM identities
                 WHERE app_name IS NOT NULL OR (app_id IS NOT NULL AND EXISTS (
                    SELECT 1 FROM clipboard_items WHERE source_app IS identities.app_id AND source_app_name IS NULL
                 ))",
            )
            .map_err(|e| e.to_string())?;
        let identities = stmt
            .query_map([], |row| Ok([row.get(0)?, row.get(1)?]))
            .map_err(|e| e.to_string())?;
        let mut matches = Vec::new();
        for identity in identities {
            let identity: [Option<String>; 2] = identity.map_err(|e| e.to_string())?;
            // SQLite's built-in lower() only handles ASCII. Normalize each distinct identity
            // in Rust to keep the existing Unicode substring semantics for names and IDs.
            let [id, name] = identity
                .each_ref()
                .map(|s| s.as_deref().unwrap_or("").to_lowercase());
            if terms.iter().all(|term| id.contains(term) || name.contains(term)) {
                matches.push(identity);
            }
        }
        Ok(matches)
    }

    /// Returns distinct source apps observed in clipboard history, ordered by most recent use.
    pub fn list_known_apps(&self, limit: usize) -> Result<Vec<SourceApp>, String> {
        let cap = limit.clamp(1, 200) as i64;
        let mut stmt = self
            .conn
            .prepare(
                "SELECT source_app, COALESCE(NULLIF(TRIM(source_app_name), ''), source_app) AS display_name, MAX(updated_at) AS last_seen
                 FROM clipboard_items
                 WHERE source_app IS NOT NULL AND TRIM(source_app) != ''
                 GROUP BY source_app
                 ORDER BY last_seen DESC
                 LIMIT ?1",
            )
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query(params![cap]).map_err(|e| e.to_string())?;
        let mut seen = std::collections::HashSet::new();
        let mut apps = Vec::new();
        while let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let id: String = row.get(0).map_err(|e| e.to_string())?;
            let name: String = row.get(1).map_err(|e| e.to_string())?;
            let key = id.trim().to_ascii_lowercase();
            if !key.is_empty() && seen.insert(key) {
                apps.push(SourceApp {
                    id: id.trim().to_string(),
                    name: name.trim().to_string(),
                });
            }
        }
        Ok(apps)
    }

    /// Stores background-extracted OCR text (and its pinyin search index) for an image item.
    /// Stores `""` when OCR found no text so the image is not repeatedly re-scanned.
    pub fn set_image_ocr_text(&mut self, id: i64, raw_text: &str) -> Result<bool, String> {
        let cleaned = compact_ocr_preview(raw_text, 4000).unwrap_or_default();
        let existing_note: Option<String> = self
            .conn
            .query_row(
                "SELECT note FROM clipboard_items WHERE id = ?1",
                params![id],
                |r| r.get(0),
            )
            .ok()
            .flatten();
        let index_src = match existing_note.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            Some(note) if !cleaned.is_empty() => format!("{cleaned} {note}"),
            Some(note) => note.to_string(),
            None => cleaned.clone(),
        };
        let pinyin = build_pinyin_index(&index_src);
        let updated = self
            .conn
            .execute(
                "UPDATE clipboard_items SET ocr_text = ?1, pinyin_index = ?2 WHERE id = ?3 AND kind = 'image'",
                params![cleaned, pinyin, id],
            )
            .map_err(|e| e.to_string())?;
        Ok(updated > 0 && !cleaned.is_empty())
    }

    /// Returns `(id, image_path)` if the given image item has not yet been OCR-indexed (`ocr_text IS NULL`).
    pub fn get_unindexed_image(&self, id: i64) -> Result<Option<(i64, String)>, String> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id, image_path FROM clipboard_items
                 WHERE id = ?1 AND kind = 'image' AND ocr_text IS NULL AND image_path IS NOT NULL AND TRIM(image_path) != ''",
            )
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query(params![id]).map_err(|e| e.to_string())?;
        if let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let row_id: i64 = row.get(0).map_err(|e| e.to_string())?;
            let path: String = row.get(1).map_err(|e| e.to_string())?;
            Ok(Some((row_id, path)))
        } else {
            Ok(None)
        }
    }

    /// Returns recent image items that do not have an OCR index yet, newest first.
    pub fn list_unindexed_images(&self, limit: usize) -> Result<Vec<(i64, String)>, String> {
        let cap = limit.clamp(1, 200) as i64;
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id, image_path FROM clipboard_items
                 WHERE kind = 'image' AND ocr_text IS NULL AND image_path IS NOT NULL AND TRIM(image_path) != ''
                 ORDER BY updated_at DESC
                 LIMIT ?1",
            )
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query(params![cap]).map_err(|e| e.to_string())?;
        let mut out = Vec::new();
        while let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let row_id: i64 = row.get(0).map_err(|e| e.to_string())?;
            let path: String = row.get(1).map_err(|e| e.to_string())?;
            out.push((row_id, path));
        }
        Ok(out)
    }

    pub fn get_by_id(&self, id: i64) -> Result<Option<(ClipItem, String)>, String> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT id, kind, content, content_hash, image_path, thumbnail_path, image_width, image_height, pinned, created_at, updated_at, source_app, source_app_name, ocr_text, note, is_template
                 FROM clipboard_items WHERE id = ?1",
            )
            .map_err(|e| e.to_string())?;

        let mut rows = stmt.query(params![id]).map_err(|e| e.to_string())?;
        if let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let kind_str: String = row.get(1).map_err(|e| e.to_string())?;
            let hash: String = row.get(3).map_err(|e| e.to_string())?;
            let image_path: Option<String> = row.get(4).map_err(|e| e.to_string())?;
            let thumbnail_path: Option<String> = row.get(5).map_err(|e| e.to_string())?;
            let width: Option<i64> = row.get(6).map_err(|e| e.to_string())?;
            let height: Option<i64> = row.get(7).map_err(|e| e.to_string())?;
            let pinned_int: i64 = row.get(8).map_err(|e| e.to_string())?;

            let kind = ClipKind::from_str(&kind_str);
            let raw_content: String = row.get(2).map_err(|e| e.to_string())?;
            let meta = classify_clip_content(&kind, &raw_content);
            let has_placeholders = kind == ClipKind::Text && row.get::<_, bool>(15).map_err(|e| e.to_string())?;
            let file_paths = if kind == ClipKind::File {
                Some(parse_file_paths(&raw_content))
            } else {
                None
            };
            let note: Option<String> = row
                .get::<_, Option<String>>(14)
                .map_err(|e| e.to_string())?
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let tags = note
                .as_deref()
                .map(super::snippet::extract_tags)
                .unwrap_or_default();

            Ok(Some((
                ClipItem {
                    id: row.get(0).map_err(|e| e.to_string())?,
                    kind,
                    content: raw_content,
                    image_path,
                    thumbnail_path,
                    thumbnail_data_url: None,
                    image_width: width.map(|v| v as u32),
                    image_height: height.map(|v| v as u32),
                    pinned: pinned_int != 0,
                    created_at: row.get(9).map_err(|e| e.to_string())?,
                    updated_at: row.get(10).map_err(|e| e.to_string())?,
                    visual_kind: Some(meta.visual_kind.to_string()),
                    preview_text: meta.preview_text,
                    char_count: meta.char_count,
                    color_rgba: meta.color_rgba,
                    url_host: meta.url_host,
                    content_truncated: false,
                    source_app: row.get(11).map_err(|e| e.to_string())?,
                    source_app_name: row.get(12).map_err(|e| e.to_string())?,
                    ocr_text: row
                        .get::<_, Option<String>>(13)
                        .map_err(|e| e.to_string())?
                        .and_then(|raw| compact_ocr_preview(&raw, 240)),
                    note,
                    tags,
                    has_placeholders,
                    file_paths,
                },
                hash,
            )))
        } else {
            Ok(None)
        }
    }

    pub fn get_content_by_id(&self, id: i64) -> Result<Option<String>, String> {
        let mut stmt = self
            .conn
            .prepare("SELECT content FROM clipboard_items WHERE id = ?1")
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query(params![id]).map_err(|e| e.to_string())?;
        if let Some(row) = rows.next().map_err(|e| e.to_string())? {
            let content: String = row.get(0).map_err(|e| e.to_string())?;
            Ok(Some(content))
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
                .prepare("SELECT image_path, thumbnail_path FROM clipboard_items WHERE pinned = 0")
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, Option<String>>(1)?,
                    ))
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

        if self.retention_days > 0 {
            let cutoff_ms =
                now_millis().saturating_sub(i64::from(self.retention_days) * 86_400_000);
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id, image_path, thumbnail_path
                     FROM clipboard_items
                     WHERE pinned = 0 AND updated_at < ?1",
                )
                .map_err(|e| e.to_string())?;
            let expired = stmt
                .query_map(params![cutoff_ms], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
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

fn regular_files(dir: &Path) -> Result<Vec<fs::DirEntry>, String> {
    let result = (|| -> io::Result<_> {
        let mut files = Vec::new();
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            if entry.file_type()?.is_file() {
                files.push(entry);
            }
        }
        Ok(files)
    })();
    result.map_err(|e| format!("Failed to read files in {}: {e}", dir.display()))
}

fn ensure_column(conn: &Connection, table: &str, column: &str, decl: &str) -> Result<(), String> {
    let exists = {
        let mut stmt = conn
            .prepare(&format!("PRAGMA table_info({table})"))
            .map_err(|e| e.to_string())?;
        let names = stmt
            .query_map([], |row| row.get::<_, String>(1))
            .map_err(|e| e.to_string())?
            .filter_map(Result::ok)
            .collect::<Vec<_>>();
        names.iter().any(|name| name == column)
    };
    if !exists {
        conn.execute(
            &format!("ALTER TABLE {table} ADD COLUMN {column} {decl}"),
            [],
        )
        .map_err(|e| format!("Failed to migrate {table}.{column}: {e}"))?;
    }
    Ok(())
}

#[derive(Default)]
struct ParsedSearch {
    like_terms: Vec<String>,
    kind_image: bool,
    kind_text: bool,
    kind_file: bool,
    pinned_only: bool,
    /// Matches against pre-computed `visual_kind` (url / code / color).
    visual_kinds: Vec<String>,
    /// Matches against source app display name or identifier.
    app_terms: Vec<String>,
    /// Matches against `#tag` labels inside `note`.
    tag_terms: Vec<String>,
}

/// Splits a raw search query into filter tokens (`type:` / `kind:` / `app:` / `#tag`) and
/// plain keywords. Plain keywords are AND-ed together against item content, note, OCR & pinyin.
fn parse_search_query(raw: &str) -> ParsedSearch {
    let mut parsed = ParsedSearch::default();
    for token in raw.split_whitespace() {
        let lower = token.to_lowercase();
        if let Some(value) = lower
            .strip_prefix("type:")
            .or_else(|| lower.strip_prefix("kind:"))
        {
            match value {
                "image" | "img" | "图片" => parsed.kind_image = true,
                "text" | "文本" => parsed.kind_text = true,
                "file" | "files" | "文件" => parsed.kind_file = true,
                "link" | "url" | "链接" => push_unique(&mut parsed.visual_kinds, "url"),
                "code" | "代码" => push_unique(&mut parsed.visual_kinds, "code"),
                "color" | "colour" | "颜色" => push_unique(&mut parsed.visual_kinds, "color"),
                "pinned" | "pin" | "置顶" => parsed.pinned_only = true,
                _ => parsed.like_terms.push(token.to_string()),
            }
            continue;
        }
        if let Some(value) = lower.strip_prefix("app:") {
            if !value.is_empty() {
                parsed.app_terms.push(value.to_string());
            }
            continue;
        }
        if let Some(tag) = token.strip_prefix('#') {
            let trimmed_tag = tag.trim();
            if !trimmed_tag.is_empty() && !trimmed_tag.chars().all(|c| c.is_ascii_hexdigit()) {
                parsed.tag_terms.push(trimmed_tag.to_lowercase());
                continue;
            }
        }
        parsed.like_terms.push(token.to_string());
    }
    parsed
}

fn push_unique(list: &mut Vec<String>, value: &str) {
    if !list.iter().any(|existing| existing == value) {
        list.push(value.to_string());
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

pub fn hash_files(paths: &[String]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"file:");
    for path in paths {
        hasher.update(path.as_bytes());
        hasher.update(b"\0");
    }
    hex_encode(&hasher.finalize())
}

pub fn parse_file_paths(raw: &str) -> Vec<String> {
    raw.lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn path_basename(path: &str) -> Option<String> {
    path.rsplit(['/', '\\'])
        .next()
        .filter(|name| !name.is_empty())
        .map(str::to_string)
}

/// Upper bound on how many characters contribute to `pinyin_index` so huge clipboard
/// payloads stay cheap to index and small in the database.
const PINYIN_INDEX_MAX_CHARS: usize = 2000;

/// Builds the lowercase search index for a text item: `<initials> <full pinyin>`, covering
/// only CJK characters (other characters are already matched by `content LIKE`).
/// Example: `"身份证号码"` → `"sfzhm shenfenzhenghaoma"`.
fn build_pinyin_index(text: &str) -> String {
    let mut initials = String::new();
    let mut full = String::new();
    for ch in text.chars().take(PINYIN_INDEX_MAX_CHARS) {
        if let Some(py) = ch.to_pinyin() {
            initials.push_str(py.first_letter());
            full.push_str(py.plain());
        }
    }
    if full.is_empty() {
        return String::new();
    }
    format!("{initials} {full}")
}

fn escape_like(input: &str) -> String {
    input
        .replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_")
}

fn compact_ocr_preview(raw: &str, max_chars: usize) -> Option<String> {
    let mut out = String::new();
    let mut prev_space = false;
    let mut count = 0usize;
    for ch in raw.trim().chars() {
        if ch.is_whitespace() {
            if !prev_space && !out.is_empty() {
                if count >= max_chars {
                    out.push('…');
                    break;
                }
                out.push(' ');
                count += 1;
                prev_space = true;
            }
        } else {
            if count >= max_chars {
                out.push('…');
                break;
            }
            out.push(ch);
            count += 1;
            prev_space = false;
        }
    }
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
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

struct ClipClassification {
    visual_kind: &'static str,
    preview_text: Option<String>,
    char_count: u32,
    color_rgba: Option<[u8; 4]>,
    url_host: Option<String>,
}

fn classify_clip_content(kind: &ClipKind, raw: &str) -> ClipClassification {
    if *kind == ClipKind::Image {
        return ClipClassification {
            visual_kind: "image",
            preview_text: None,
            char_count: 0,
            color_rgba: None,
            url_host: None,
        };
    }

    if *kind == ClipKind::File {
        let paths = parse_file_paths(raw);
        let first_name = paths
            .first()
            .and_then(|p| path_basename(p))
            .unwrap_or_else(|| raw.trim().to_string());
        let preview = if paths.len() > 1 {
            format!("{first_name} +{}", paths.len() - 1)
        } else {
            first_name
        };
        return ClipClassification {
            visual_kind: "file",
            preview_text: Some(preview),
            char_count: paths.len() as u32,
            color_rgba: None,
            url_host: None,
        };
    }

    let char_count = raw.chars().count() as u32;
    let trimmed = raw.trim();
    let preview = collapse_preview(trimmed, 200);

    if trimmed.len() <= 42 {
        if let Some((rgba, display)) = parse_color_literal(trimmed) {
            return ClipClassification {
                visual_kind: "color",
                preview_text: Some(display),
                char_count,
                color_rgba: Some(rgba),
                url_host: None,
            };
        }
    }

    if let Some(host) = extract_single_line_http_host(trimmed) {
        return ClipClassification {
            visual_kind: "url",
            preview_text: Some(preview),
            char_count,
            color_rgba: None,
            url_host: Some(host),
        };
    }

    if looks_like_code(trimmed) {
        return ClipClassification {
            visual_kind: "code",
            preview_text: Some(preview),
            char_count,
            color_rgba: None,
            url_host: None,
        };
    }

    ClipClassification {
        visual_kind: "text",
        preview_text: Some(preview),
        char_count,
        color_rgba: None,
        url_host: None,
    }
}

fn collapse_preview(s: &str, max_chars: usize) -> String {
    let mut out = String::with_capacity(s.len().min(max_chars * 2));
    let mut count = 0usize;
    let mut last_ws = false;
    let mut truncated = false;

    for ch in s.chars() {
        if ch.is_whitespace() {
            if !last_ws && count > 0 {
                if count >= max_chars {
                    truncated = true;
                    break;
                }
                out.push(' ');
                count += 1;
                last_ws = true;
            }
        } else {
            if count >= max_chars {
                truncated = true;
                break;
            }
            out.push(ch);
            count += 1;
            last_ws = false;
        }
    }
    if truncated {
        out.push('…');
    }
    out
}

fn parse_color_literal(s: &str) -> Option<([u8; 4], String)> {
    if let Some(hex) = s.strip_prefix('#') {
        if !hex.chars().all(|c| c.is_ascii_hexdigit()) {
            return None;
        }
        match hex.len() {
            3 => {
                let v = u32::from_str_radix(hex, 16).ok()?;
                let r = (((v >> 8) & 0xF) * 17) as u8;
                let g = (((v >> 4) & 0xF) * 17) as u8;
                let b = ((v & 0xF) * 17) as u8;
                return Some(([r, g, b, 255], s.to_ascii_uppercase()));
            }
            6 => {
                let v = u32::from_str_radix(hex, 16).ok()?;
                return Some((
                    [((v >> 16) & 0xFF) as u8, ((v >> 8) & 0xFF) as u8, (v & 0xFF) as u8, 255],
                    s.to_ascii_uppercase(),
                ));
            }
            8 => {
                let v = u32::from_str_radix(hex, 16).ok()?;
                return Some((
                    [
                        ((v >> 24) & 0xFF) as u8,
                        ((v >> 16) & 0xFF) as u8,
                        ((v >> 8) & 0xFF) as u8,
                        (v & 0xFF) as u8,
                    ],
                    s.to_ascii_uppercase(),
                ));
            }
            _ => return None,
        }
    }

    let lower = s.to_ascii_lowercase();
    let inner = lower
        .strip_prefix("rgb(")
        .or_else(|| lower.strip_prefix("rgba("))?
        .strip_suffix(')')?;
    let parts: Vec<f64> = inner
        .split(',')
        .map(|p| p.trim().parse::<f64>())
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    if parts.len() != 3 && parts.len() != 4 {
        return None;
    }
    let r = parts[0].clamp(0.0, 255.0).round() as u8;
    let g = parts[1].clamp(0.0, 255.0).round() as u8;
    let b = parts[2].clamp(0.0, 255.0).round() as u8;
    let a = if parts.len() == 4 {
        (parts[3].clamp(0.0, 1.0) * 255.0).round() as u8
    } else {
        255
    };
    Some(([r, g, b, a], s.to_string()))
}

fn fit_thumbnail_dims(width: u32, height: u32, max_dim: u32) -> (u32, u32) {
    if width == 0 || height == 0 || max_dim == 0 {
        return (1, 1);
    }
    if width >= height {
        let h = ((height as f64 / width as f64) * max_dim as f64).round() as u32;
        (max_dim, h.max(1))
    } else {
        let w = ((width as f64 / height as f64) * max_dim as f64).round() as u32;
        (w.max(1), max_dim)
    }
}

fn extract_single_line_http_host(s: &str) -> Option<String> {
    if s.contains('\n') || s.contains('\r') || s.contains(' ') {
        return None;
    }
    let rest = if s
        .as_bytes()
        .get(..8)
        .is_some_and(|b| b.eq_ignore_ascii_case(b"https://"))
    {
        &s[8..]
    } else if s
        .as_bytes()
        .get(..7)
        .is_some_and(|b| b.eq_ignore_ascii_case(b"http://"))
    {
        &s[7..]
    } else {
        return None;
    };
    let authority = rest.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit('@').next()?;
    let host = if host_port.starts_with('[') {
        host_port.split(']').next()?.trim_start_matches('[')
    } else {
        host_port.split(':').next()?
    };
    if host.is_empty() || !host.contains('.') && host != "localhost" {
        return None;
    }
    Some(host.to_string())
}

fn looks_like_code(s: &str) -> bool {
    if s.len() < 4 {
        return false;
    }
    if ((s.starts_with('{') && s.ends_with('}')) || (s.starts_with('[') && s.ends_with(']')))
        && (s.contains(':') || s.contains('"'))
    {
        return true;
    }
    const PREFIXES: &[&str] = &[
        "func ", "fn ", "const ", "let ", "var ", "import ", "export ", "class ", "struct ",
        "enum ", "def ", "SELECT ", "curl ", "git ", "docker ", "cargo ", "swift ", "npm ",
        "#!/", "using ", "public ", "private ", "namespace ", "async ", "await ",
    ];
    if PREFIXES.iter().any(|p| s.starts_with(p)) {
        return true;
    }
    s.contains('\n')
        && (s.contains("->")
            || s.contains("=>")
            || s.contains("();")
            || s.contains(" {\n")
            || s.contains(" {\r\n"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::thread;
    use std::time::Duration;

    fn temp_store(name: &str) -> (ClipboardStore, PathBuf) {
        let dir = std::env::temp_dir().join(format!("pinclip_core_test_{name}_{}", now_millis()));
        let store = ClipboardStore::open(&dir).expect("open store");
        (store, dir)
    }

    #[test]
    fn dedups_text_and_orders_newest_first() {
        let (mut store, dir) = temp_store("text_dedup");
        let (id1, _) = store.upsert_text("first clip", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (id2, _) = store.upsert_text("second clip", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (id1_again, _) = store.upsert_text("first clip", None).unwrap();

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
        let (id, _) = store.upsert_image(4, 4, &rgba, None).unwrap();

        let items = store
            .list(&ClipQuery {
                filter: Some("image".to_string()),
                include_thumbnail_data_url: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].kind, ClipKind::Image);
        assert!(items[0].thumbnail_path.is_some());
        assert!(items[0]
            .thumbnail_data_url
            .as_deref()
            .unwrap_or("")
            .starts_with("data:image/png;base64,"));
        let img_path = items[0].image_path.clone().unwrap();
        assert!(Path::new(&img_path).exists());

        store.delete(id).unwrap();
        assert!(!Path::new(&img_path).exists());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn prunes_by_count_and_retention_days_while_preserving_pinned() {
        let (mut store, dir) = temp_store("retention");
        let (pinned_id, _) = store.upsert_text("pinned old", None).unwrap();
        store.toggle_pin(pinned_id).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (old_id, _) = store.upsert_text("expired unpinned", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_id2, _) = store.upsert_text("recent 1", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_id3, _) = store.upsert_text("recent 2", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_id4, _) = store.upsert_text("recent 3", None).unwrap();

        let ten_days_ago = now_millis() - 10 * 86_400_000;
        store
            .conn
            .execute(
                "UPDATE clipboard_items SET updated_at = ?1 WHERE id IN (?2, ?3)",
                params![ten_days_ago, pinned_id, old_id],
            )
            .unwrap();

        let deleted = store.set_retention(2, 7).unwrap();
        assert_eq!(deleted, 2);

        let remaining = store.list(&ClipQuery::default()).unwrap();
        let contents: Vec<&str> = remaining.iter().map(|i| i.content.as_str()).collect();
        assert_eq!(contents.len(), 3);
        assert!(contents.contains(&"pinned old"));
        assert!(contents.contains(&"recent 2"));
        assert!(contents.contains(&"recent 3"));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn classifies_smart_cards_and_truncates_summary_only_payload() {
        let (mut store, dir) = temp_store("smart_summary");
        let long_text = "a".repeat(20_000);
        let (long_id, _) = store.upsert_text(&long_text, None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_color_id, _) = store.upsert_text("#3b82f6", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_url_id, _) = store.upsert_text("https://github.com/rust-lang/rust", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (_code_id, _) = store
            .upsert_text("fn main() {\n    println!(\"hi\");\n}", None)
            .unwrap();

        let items = store
            .list(&ClipQuery {
                summary_only: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(items.len(), 4);

        // Newest first: code, url, color, long_text
        assert_eq!(items[0].visual_kind.as_deref(), Some("code"));
        assert!(!items[0].content_truncated);

        assert_eq!(items[1].visual_kind.as_deref(), Some("url"));
        assert_eq!(items[1].url_host.as_deref(), Some("github.com"));

        assert_eq!(items[2].visual_kind.as_deref(), Some("color"));
        assert_eq!(items[2].color_rgba, Some([0x3B, 0x82, 0xF6, 0xFF]));

        assert_eq!(items[3].id, long_id);
        assert_eq!(items[3].visual_kind.as_deref(), Some("text"));
        assert_eq!(items[3].char_count, 20_000);
        assert!(items[3].content_truncated);
        assert!(items[3].content.len() < 300);

        let full = store.get_content_by_id(long_id).unwrap().unwrap();
        assert_eq!(full.len(), 20_000);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn handles_multibyte_utf8_without_panicking() {
        let (mut store, dir) = temp_store("utf8_safety");
        let samples = [
            "你好世",                   // 9 bytes: byte 7 & 8 both land mid-character
            "中文测试剪贴板内容",        // CJK single line > 8 bytes
            "🎉🚀🔥✨",                 // 4-byte emoji
            "ab中文测试123",            // mixed ASCII + CJK crossing byte 7/8
            "HTTPS://Example.COM/中文路径",
            "http://localhost:8080/api",
            "https://",
            "http://",
        ];
        for s in samples {
            store.upsert_text(s, None).unwrap();
            thread::sleep(Duration::from_millis(2));
        }

        let items = store
            .list(&ClipQuery {
                summary_only: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(items.len(), samples.len());

        let url_hosts: Vec<Option<&str>> = items.iter().map(|i| i.url_host.as_deref()).collect();
        assert!(url_hosts.contains(&Some("Example.COM")));
        assert!(url_hosts.contains(&Some("localhost")));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn search_supports_multi_keyword_type_and_app_tokens() {
        let (mut store, dir) = temp_store("search_tokens");
        let chrome = SourceApp {
            id: r"C:\Program Files\Google\Chrome\chrome.exe".to_string(),
            name: "chrome".to_string(),
        };
        let editor = SourceApp {
            id: "code.exe".to_string(),
            name: "Code".to_string(),
        };

        store.upsert_text("hello world from chrome", Some(&chrome)).unwrap();
        thread::sleep(Duration::from_millis(2));
        store.upsert_text("hello rust", Some(&editor)).unwrap();
        thread::sleep(Duration::from_millis(2));
        store.upsert_text("https://example.com/docs", Some(&chrome)).unwrap();
        thread::sleep(Duration::from_millis(2));
        store.upsert_text("fn main() {\n    println!(\"hi\");\n}", Some(&editor)).unwrap();
        thread::sleep(Duration::from_millis(2));
        let (img_id, _) = store
            .upsert_image(4, 4, &[255u8; 64], Some(&chrome))
            .unwrap();
        store.toggle_pin(img_id).unwrap();

        let q = |s: &str| {
            store
                .list(&ClipQuery {
                    query: Some(s.to_string()),
                    limit: Some(50),
                    ..Default::default()
                })
                .unwrap()
        };

        // Plain keywords are AND-ed and case-insensitive for ASCII.
        let hits = q("hello world");
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].content, "hello world from chrome");
        assert_eq!(hits[0].source_app_name.as_deref(), Some("chrome"));
        assert_eq!(hits[0].source_app.as_deref(), Some(chrome.id.as_str()));

        // type: filters
        assert_eq!(q("type:link").len(), 1);
        assert_eq!(q("type:code").len(), 1);
        assert_eq!(q("type:image").len(), 1);
        assert_eq!(q("type:pinned").len(), 1);
        assert_eq!(q("type:text").len(), 4);
        assert_eq!(q("type:pinned type:image").len(), 1);

        // app: matches display name or identifier, case-insensitive
        assert_eq!(q("app:chrome").len(), 3);
        assert_eq!(q("app:CODE.EXE").len(), 2);

        let known = store.list_known_apps(20).unwrap();
        assert_eq!(known.len(), 2);
        assert!(known.iter().any(|a| a.id == chrome.id && a.name == chrome.name));
        assert!(known.iter().any(|a| a.id == editor.id && a.name == editor.name));

        // Combined keyword + app token + type token
        let combo = q("hello app:code");
        assert_eq!(combo.len(), 1);
        assert_eq!(combo[0].content, "hello rust");
        assert_eq!(q("EXAMPLE type:link").len(), 1);
        assert_eq!(q("EXAMPLE type:image").len(), 0);
        assert!(q("app:missing").is_empty());

        // Image OCR indexing enables text & pinyin search for screenshots
        let unindexed = store.list_unindexed_images(10).unwrap();
        assert_eq!(unindexed.len(), 1);
        assert_eq!(unindexed[0].0, img_id);
        assert!(store
            .set_image_ocr_text(img_id, "订单号 ORD-2026-8899\n连接超时报错")
            .unwrap());
        assert!(store.list_unindexed_images(10).unwrap().is_empty());

        let ocr_hits = store
            .list(&ClipQuery {
                query: Some("ORD-2026-8899".to_string()),
                limit: Some(50),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(ocr_hits.len(), 1);
        assert_eq!(ocr_hits[0].id, img_id);
        assert!(ocr_hits[0]
            .ocr_text
            .as_deref()
            .unwrap_or("")
            .contains("订单号"));

        let pinyin_ocr_hits = store
            .list(&ClipQuery {
                query: Some("baocuo".to_string()),
                limit: Some(50),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(pinyin_ocr_hits.len(), 1);
        assert_eq!(pinyin_ocr_hits[0].id, img_id);

        // File entries + type:file filter
        let (file_id, _) = store
            .upsert_files(
                &[
                    "/Users/alice/需求文档.pdf".to_string(),
                    "/Users/alice/notes.md".to_string(),
                ],
                Some(&chrome),
            )
            .unwrap();
        let file_hits = store
            .list(&ClipQuery {
                query: Some("type:file".to_string()),
                limit: Some(50),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(file_hits.len(), 1);
        assert_eq!(file_hits[0].id, file_id);
        assert_eq!(file_hits[0].preview_text.as_deref(), Some("需求文档.pdf +1"));
        assert_eq!(file_hits[0].file_paths.as_ref().map(Vec::len), Some(2));

        // Snippet note, #tags, pinyin search on note, and placeholder detection
        let (tpl_id, _) = store
            .upsert_text("SELECT * FROM orders WHERE day = '{{date}}';", Some(&editor))
            .unwrap();
        let updated = store
            .update_snippet(tpl_id, Some("查订单模板 #sql #常用"), None)
            .unwrap();
        assert_eq!(updated.note.as_deref(), Some("查订单模板 #sql #常用"));
        assert_eq!(updated.tags, vec!["sql", "常用"]);
        assert!(!updated.has_placeholders);
        assert_eq!(updated.content, "SELECT * FROM orders WHERE day = '{{date}}';");
        let saved_template = store
            .update_snippet(tpl_id, updated.note.as_deref(), Some(&updated.content))
            .unwrap();
        assert!(saved_template.has_placeholders);

        let tag_hits = store
            .list(&ClipQuery {
                query: Some("#sql".to_string()),
                limit: Some(50),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(tag_hits.len(), 1);
        assert_eq!(tag_hits[0].id, tpl_id);
        assert!(tag_hits[0].has_placeholders);

        let note_pinyin_hits = store
            .list(&ClipQuery {
                query: Some("chadingdan".to_string()),
                limit: Some(50),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(note_pinyin_hits.len(), 1);
        assert_eq!(note_pinyin_hits[0].id, tpl_id);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn filtered_search_applies_limit_after_matching_unicode_app_and_kind() {
        let (mut store, dir) = temp_store("limited_unicode_app_search");
        let editor = SourceApp {
            id: "org.example.Ωmega".into(),
            name: "Éditeur".into(),
        };
        let other = SourceApp {
            id: "org.example.other".into(),
            name: editor.name.clone(),
        };
        let (old, _) = store
            .upsert_text("https://example.test/old", Some(&editor))
            .unwrap();
        let (new, _) = store
            .upsert_text("https://example.test/new", Some(&editor))
            .unwrap();
        store.upsert_text("plain text", Some(&editor)).unwrap();
        let (other_id, _) = store
            .upsert_text("https://example.test/other", Some(&other))
            .unwrap();
        store
            .upsert_text("https://example.test/no-source", None)
            .unwrap();
        store
            .conn
            .execute("UPDATE clipboard_items SET updated_at = id", [])
            .unwrap();

        let mut query = ClipQuery {
            query: Some("type:link app:ÉDITEUR app:ΩMEGA".into()),
            limit: Some(1),
            ..ClipQuery::default()
        };
        let ids = |query: &ClipQuery| {
            store
                .list(query)
                .unwrap()
                .iter()
                .map(|item| item.id)
                .collect::<Vec<_>>()
        };
        assert_eq!(ids(&query), vec![new]);
        query.limit = Some(2);
        assert_eq!(ids(&query), vec![new, old]);
        store.conn
            .execute("UPDATE clipboard_items SET source_app = NULL WHERE id = ?1", [other_id])
            .unwrap();
        query.query = Some("https app:ÉDITEUR".into());
        assert_eq!(ids(&query), vec![other_id, new]);
        drop(store);
        let _ = fs::remove_file(dir.join("clipboard.db"));
        let _ = fs::remove_dir(dir.join("clipboard_images"));
        let _ = fs::remove_dir(dir);
    }

    #[test]
    fn builds_pinyin_index_from_cjk_characters_only() {
        assert_eq!(
            build_pinyin_index("身份证号码"),
            "sfzhm shenfenzhenghaoma"
        );
        assert_eq!(build_pinyin_index("hello world 123"), "");
    }

    #[test]
    fn search_matches_pinyin_initials_and_full_pinyin() {
        let (mut store, dir) = temp_store("pinyin_search");
        store.upsert_text("身份证号码", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        store.upsert_text("我的身份证丢了", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        store.upsert_text("sfz literal text", None).unwrap();
        thread::sleep(Duration::from_millis(2));
        store.upsert_text("hello world", None).unwrap();

        let q = |s: &str| {
            store
                .list(&ClipQuery {
                    query: Some(s.to_string()),
                    limit: Some(50),
                    ..Default::default()
                })
                .unwrap()
        };

        // Initials match both Chinese items and the literal "sfz" text; ASCII is case-insensitive.
        assert_eq!(q("SFZ").len(), 3);
        assert_eq!(q("sfzhm").len(), 1);
        assert_eq!(q("sfzhm")[0].content, "身份证号码");
        assert_eq!(q("wdsfz").len(), 1);
        assert_eq!(q("wdsfz")[0].content, "我的身份证丢了");

        // Full pinyin matches as well.
        assert_eq!(q("shenfen").len(), 2);
        assert_eq!(q("shenfenzhenghaoma").len(), 1);

        // Terms stay AND-ed and can mix pinyin with literal content tokens.
        assert_eq!(q("sfz 号码").len(), 1);
        assert!(q("sfz hello").is_empty());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn migrates_legacy_table_with_source_app_columns_and_keeps_rows() {
        let dir = std::env::temp_dir().join(format!("pinclip_core_test_legacy_{}", now_millis()));
        fs::create_dir_all(&dir).unwrap();
        {
            let conn = rusqlite::Connection::open(dir.join("clipboard.db")).unwrap();
            conn.execute_batch(
                "CREATE TABLE clipboard_items (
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
                INSERT INTO clipboard_items (kind, content, content_hash, created_at, updated_at)
                VALUES ('text', 'legacy row', 'legacy-hash', 1, 1);
                INSERT INTO clipboard_items (kind, content, content_hash, created_at, updated_at)
                VALUES ('text', '身份证 legacy', 'legacy-hash-zh', 2, 2);",
            )
            .unwrap();
        }

        let mut store = ClipboardStore::open(&dir).unwrap();
        let items = store.list(&ClipQuery::default()).unwrap();
        assert_eq!(items.len(), 2);
        assert!(items.iter().any(|i| i.content == "legacy row" && i.source_app.is_none()));

        // Legacy rows get a pinyin index backfilled on open.
        let pinyin_hits = store
            .list(&ClipQuery {
                query: Some("sfz".to_string()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(pinyin_hits.len(), 1);
        assert_eq!(pinyin_hits[0].content, "身份证 legacy");

        // New writes with source metadata work on the migrated table.
        let src = SourceApp {
            id: "com.example.Editor".to_string(),
            name: "Editor".to_string(),
        };
        store.upsert_text("fresh row", Some(&src)).unwrap();
        let hits = store
            .list(&ClipQuery {
                query: Some("app:editor".to_string()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].content, "fresh row");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn importing_legacy_backup_backfills_pinyin_index() {
        let (mut dst, dst_dir) = temp_store("pinyin_import_dst");
        let legacy_dir = std::env::temp_dir().join(format!(
            "pinclip_core_test_pinyin_legacy_backup_{}",
            now_millis()
        ));
        fs::create_dir_all(&legacy_dir).unwrap();
        let legacy_db = legacy_dir.join("legacy.db");
        {
            let conn = rusqlite::Connection::open(&legacy_db).unwrap();
            conn.execute_batch(
                "CREATE TABLE clipboard_items (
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
                INSERT INTO clipboard_items (kind, content, content_hash, created_at, updated_at)
                VALUES ('text', '身份证备份', 'legacy-backup-zh', 1, 1);",
            )
            .unwrap();
        }

        dst.import_from_database(&legacy_db).unwrap();
        let hits = dst
            .list(&ClipQuery {
                query: Some("sfz".to_string()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].content, "身份证备份");

        let _ = fs::remove_dir_all(dst_dir);
        let _ = fs::remove_dir_all(legacy_dir);
    }

    #[test]
    fn imports_database_replaces_rows_rewrites_image_paths_and_resets_sequence() {
        let (mut dst, dst_dir) = temp_store("import_dst");
        let (mut src, src_dir) = temp_store("import_src");
        let (img_id, _) = src.upsert_image(4, 4, &[9u8; 64], None).unwrap();
        src.upsert_text(
            "from backup",
            Some(&SourceApp {
                id: "app.exe".to_string(),
                name: "App".to_string(),
            }),
        )
        .unwrap();
        // Simulate foreign absolute paths from another machine / OS.
        src.conn
            .execute(
                "UPDATE clipboard_items SET image_path = '/Users/other/Library/Clip/abc.png', \
                 thumbnail_path = 'C:\\Users\\other\\abc_thumb.png' WHERE id = ?1",
                params![img_id],
            )
            .unwrap();
        let snapshot = src_dir.join("snapshot.db");
        src.vacuum_into(&snapshot).unwrap();

        dst.upsert_text("local only", None).unwrap();
        dst.import_from_database(&snapshot).unwrap();

        let items = dst.list(&ClipQuery::default()).unwrap();
        assert_eq!(items.len(), 2);
        assert!(items.iter().any(|i| i.content == "from backup"
            && i.source_app_name.as_deref() == Some("App")));
        assert!(items.iter().all(|i| i.content != "local only"));

        let image = items.iter().find(|i| i.kind == ClipKind::Image).unwrap();
        let dst_images = dst.images_dir.to_string_lossy().to_string();
        let image_path = image.image_path.as_deref().unwrap();
        assert!(image_path.starts_with(&dst_images));
        assert!(image_path.ends_with("abc.png"));
        assert!(image
            .thumbnail_path
            .as_deref()
            .unwrap()
            .ends_with("abc_thumb.png"));

        // New inserts continue after the highest restored id.
        let (new_id, _) = dst.upsert_text("after restore", None).unwrap();
        let max_restored = items.iter().map(|i| i.id).max().unwrap();
        assert!(new_id > max_restored);

        let _ = fs::remove_dir_all(dst_dir);
        let _ = fs::remove_dir_all(src_dir);
    }
}
