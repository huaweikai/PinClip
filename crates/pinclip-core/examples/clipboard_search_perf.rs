//! Run with `cargo run --release -p pinclip-core --example clipboard_search_perf`.
//! Peak memory counts live Rust allocation bytes above the start of one query.
use std::alloc::{GlobalAlloc, Layout, System};
use std::fs;
use std::hint::black_box;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use pinclip_core::clipboard::store::{ClipQuery, ClipboardStore};
use rusqlite::{params, Connection};

static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

struct CountingAllocator;

fn add_live(bytes: usize) {
    let live = LIVE.fetch_add(bytes, Relaxed) + bytes;
    PEAK.fetch_max(live, Relaxed);
}

unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            add_live(layout.size());
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size(), Relaxed);
        unsafe { System.dealloc(ptr, layout) };
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        let ptr = unsafe { System.realloc(ptr, layout, size) };
        if !ptr.is_null() {
            if size >= layout.size() {
                add_live(size - layout.size());
            } else {
                LIVE.fetch_sub(layout.size() - size, Relaxed);
            }
        }
        ptr
    }
}

#[global_allocator]
static ALLOCATOR: CountingAllocator = CountingAllocator;

struct FixtureDir(PathBuf);

impl FixtureDir {
    fn new() -> std::io::Result<Self> {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
        let path = std::env::temp_dir().join(format!(
            "pinclip-search-perf-{}-{}",
            std::process::id(),
            stamp.as_nanos()
        ));
        fs::create_dir(&path)?;
        Ok(Self(path))
    }
}

impl Drop for FixtureDir {
    fn drop(&mut self) {
        for name in ["clipboard.db", "clipboard.db-wal", "clipboard.db-shm"] {
            let _ = fs::remove_file(self.0.join(name));
        }
        let _ = fs::remove_dir(self.0.join("clipboard_images"));
        let _ = fs::remove_dir(&self.0);
    }
}

fn seed(dir: &Path, count: i64) -> rusqlite::Result<()> {
    let mut conn = Connection::open(dir.join("clipboard.db"))?;
    let tx = conn.transaction()?;
    {
        let mut insert = tx.prepare(
            "INSERT INTO clipboard_items
             (kind, content, content_hash, created_at, updated_at, source_app, source_app_name)
             VALUES (?1, ?2, ?3, ?3, ?3, ?4, ?5)",
        )?;
        let paragraph =
            "Synthetic clipboard history sample with Unicode 剪贴板 content. ".repeat(20);
        for id in 1..=count {
            let (kind, content) = match id % 20 {
                0 => ("text", format!("https://example.invalid/item/{id}")),
                1 => ("text", format!("const key = {id};")),
                2 => ("file", format!(r#"["/samples/file-{id}.txt"]"#)),
                3 => ("image", String::new()),
                _ => ("text", format!("{id} {paragraph}")),
            };
            let (source, name) = if id % 100 == 0 {
                ("org.example.Rare", "Rare")
            } else if id % 5 == 0 {
                ("org.example.Other", "Other")
            } else {
                ("org.example.Editor", "Editor")
            };
            insert.execute(params![kind, content, id, source, name])?;
        }
    }
    tx.commit()
}

fn measure(
    store: &ClipboardStore,
    query: Option<&str>,
    samples: usize,
) -> Result<(usize, u128, u128, usize), String> {
    let req = ClipQuery {
        query: query.map(str::to_owned),
        summary_only: true,
        ..ClipQuery::default()
    };
    let expected = store.list(&req)?.len();
    let mut times = Vec::with_capacity(samples);
    let mut max_peak = 0;
    for _ in 0..samples {
        let start_bytes = LIVE.load(Relaxed);
        PEAK.store(start_bytes, Relaxed);
        let start = Instant::now();
        let results = black_box(store.list(black_box(&req))?);
        times.push(start.elapsed().as_micros());
        max_peak = max_peak.max(PEAK.load(Relaxed).saturating_sub(start_bytes));
        assert_eq!(results.len(), expected);
    }
    times.sort_unstable();
    let p95 = (samples * 95).div_ceil(100) - 1;
    Ok((expected, times[samples / 2], times[p95], max_peak))
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    println!("rows,query,results,median_us,p95_us,peak_rust_bytes");
    for count in [500, 20_000] {
        let dir = FixtureDir::new()?;
        let store = ClipboardStore::open(&dir.0)?;
        seed(&dir.0, count)?;
        for (label, query) in [
            ("panel", None),
            ("app_dense", Some("app:editor")),
            ("app_sparse", Some("app:rare")),
            ("url_app", Some("type:link app:other")),
            ("app_miss", Some("app:missing")),
        ] {
            let (results, median, p95, peak) = measure(&store, query, 60)?;
            println!("{count},{label},{results},{median},{p95},{peak}");
        }
    }
    Ok(())
}
