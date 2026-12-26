#[cfg(target_os = "windows")]
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use ort::environment::Environment;
#[cfg(target_os = "windows")]
use sha2::{Digest, Sha256};

#[cfg(target_os = "windows")]
const HASH_BUF_BYTES: usize = 64 * 1024;

static ORT_ENV: OnceLock<Environment> = OnceLock::new();
static ORT_INIT_LOCK: Mutex<()> = Mutex::new(());

pub const fn runtime_library_rel_path() -> &'static str {
    #[cfg(target_os = "windows")]
    {
        "lib/onnxruntime.dll"
    }
    #[cfg(target_os = "macos")]
    {
        "lib/libonnxruntime.dylib"
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        "lib/libonnxruntime.so"
    }
}

pub fn runtime_library_path(pack_dir: &Path) -> PathBuf {
    pack_dir.join(runtime_library_rel_path())
}

pub fn default_intra_threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(2)
        .clamp(1, 4)
}

/// Initializes the process-wide ONNX Runtime environment once from a capability pack's dynamic library.
/// Both `privacy-ner` and `ocr-ppocr` share this environment when loaded in the same process.
/// Once initialized, subsequent calls return immediately without re-reading or hashing the DLL.
pub fn ensure_environment_for_pack(
    pack_dir: &Path,
    data_dir: &Path,
) -> Result<&'static Environment, String> {
    if let Some(env) = ORT_ENV.get() {
        return Ok(env);
    }
    let _guard = ORT_INIT_LOCK
        .lock()
        .map_err(|_| "ONNX Runtime 初始化锁异常".to_string())?;
    if let Some(env) = ORT_ENV.get() {
        return Ok(env);
    }
    let lib_path = prepare_runtime_library_locked(pack_dir, data_dir)?;
    if !lib_path.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", lib_path.display()));
    }
    let builder =
        ort::init_from(&lib_path).map_err(|e| format!("加载 ONNX Runtime 运行库失败: {e}"))?;
    let env = builder
        .with_name("pinclip")
        .with_telemetry(false)
        .build()
        .map_err(|e| format!("初始化 ONNX Runtime 环境失败: {e}"))?;
    let _ = ORT_ENV.set(env);
    ORT_ENV
        .get()
        .ok_or_else(|| "初始化 ONNX Runtime 环境失败".to_string())
}

#[cfg(target_os = "windows")]
fn hash_file_prefix_hex(path: &Path) -> Result<String, String> {
    let mut file =
        std::fs::File::open(path).map_err(|e| format!("读取 ONNX Runtime 运行库失败: {e}"))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; HASH_BUF_BYTES];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("读取 ONNX Runtime 运行库失败: {e}"))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    Ok(digest
        .iter()
        .take(8)
        .map(|b| format!("{b:02x}"))
        .collect::<String>())
}

#[cfg(target_os = "windows")]
fn prepare_runtime_library_locked(pack_dir: &Path, data_dir: &Path) -> Result<PathBuf, String> {
    let source = runtime_library_path(pack_dir);
    if !source.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", source.display()));
    }
    // Windows locks mapped DLL files, so load from a content-addressed copy under the
    // data directory instead of the pack dir; this keeps user packs removable and replaceable
    // and deduplicates identical ORT DLLs across multiple capability packs.
    let hash = hash_file_prefix_hex(&source)?;
    let runtime_dir = data_dir.join("packs").join("runtime");
    std::fs::create_dir_all(&runtime_dir)
        .map_err(|e| format!("创建运行库缓存目录失败: {e}"))?;
    let target = runtime_dir.join(format!("onnxruntime-{hash}.dll"));
    if !target.is_file() {
        let tmp = runtime_dir.join(format!(".onnxruntime-{hash}.{}.tmp", std::process::id()));
        if let Err(err) = std::fs::copy(&source, &tmp) {
            let _ = std::fs::remove_file(&tmp);
            return Err(format!("写入运行库缓存失败: {err}"));
        }
        if let Err(err) = std::fs::rename(&tmp, &target) {
            let _ = std::fs::remove_file(&tmp);
            if !target.is_file() {
                return Err(format!("安装运行库缓存失败: {err}"));
            }
        }
    }
    // Best-effort cleanup of superseded runtimes; locked ones are skipped until next launch.
    if let Ok(entries) = std::fs::read_dir(&runtime_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path == target {
                continue;
            }
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with("onnxruntime-") && name.ends_with(".dll") {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
    Ok(target)
}

#[cfg(not(target_os = "windows"))]
fn prepare_runtime_library_locked(pack_dir: &Path, _data_dir: &Path) -> Result<PathBuf, String> {
    let source = runtime_library_path(pack_dir);
    if !source.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", source.display()));
    }
    Ok(source)
}

#[cfg(all(test, target_os = "windows"))]
mod tests {
    use super::*;

    #[test]
    fn streaming_hash_matches_direct_sha256_prefix() {
        let path = std::env::temp_dir().join(format!(
            "pinclip_ort_hash_test_{}.bin",
            std::process::id()
        ));
        let payload = vec![0x5Au8; HASH_BUF_BYTES * 2 + 137];
        std::fs::write(&path, &payload).expect("write temp file");
        let actual = hash_file_prefix_hex(&path).expect("stream hash");
        let _ = std::fs::remove_file(&path);
        let expected = Sha256::digest(&payload)
            .iter()
            .take(8)
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        assert_eq!(actual, expected);
    }
}
