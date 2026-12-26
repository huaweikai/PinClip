use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use ort::environment::Environment;
#[cfg(target_os = "windows")]
use sha2::{Digest, Sha256};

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
pub fn ensure_environment(lib_path: &Path) -> Result<&'static Environment, String> {
    if let Some(env) = ORT_ENV.get() {
        return Ok(env);
    }
    let _guard = ORT_INIT_LOCK
        .lock()
        .map_err(|_| "ONNX Runtime 初始化锁异常".to_string())?;
    if let Some(env) = ORT_ENV.get() {
        return Ok(env);
    }
    if !lib_path.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", lib_path.display()));
    }
    let builder =
        ort::init_from(lib_path).map_err(|e| format!("加载 ONNX Runtime 运行库失败: {e}"))?;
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
pub fn prepare_runtime_library(pack_dir: &Path, data_dir: &Path) -> Result<PathBuf, String> {
    let _guard = ORT_INIT_LOCK
        .lock()
        .map_err(|_| "ONNX Runtime 缓存锁异常".to_string())?;
    let source = runtime_library_path(pack_dir);
    if !source.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", source.display()));
    }
    // Windows locks mapped DLL files, so load from a content-addressed copy under the
    // data directory instead of the pack dir; this keeps user packs removable and replaceable
    // and deduplicates identical ORT DLLs across multiple capability packs.
    let bytes = std::fs::read(&source)
        .map_err(|e| format!("读取 ONNX Runtime 运行库失败: {e}"))?;
    let digest = Sha256::digest(&bytes);
    let hash = digest
        .iter()
        .take(8)
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let runtime_dir = data_dir.join("packs").join("runtime");
    std::fs::create_dir_all(&runtime_dir)
        .map_err(|e| format!("创建运行库缓存目录失败: {e}"))?;
    let target = runtime_dir.join(format!("onnxruntime-{hash}.dll"));
    if !target.is_file() {
        let tmp = runtime_dir.join(format!(".onnxruntime-{hash}.{}.tmp", std::process::id()));
        std::fs::write(&tmp, &bytes).map_err(|e| format!("写入运行库缓存失败: {e}"))?;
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
pub fn prepare_runtime_library(pack_dir: &Path, _data_dir: &Path) -> Result<PathBuf, String> {
    let source = runtime_library_path(pack_dir);
    if !source.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", source.display()));
    }
    Ok(source)
}
