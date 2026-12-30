use std::fs;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zip::ZipArchive;

use crate::ocr_pack;
use crate::privacy_pack;

pub const MAX_MANIFEST_BYTES: u64 = 2 * 1024 * 1024;
pub const MAX_PACK_FILE_BYTES: u64 = 512 * 1024 * 1024;
const STREAM_BUF_BYTES: usize = 64 * 1024;

/// Static contract for a registered optional capability pack.
/// Adding a new optional module only requires registering one `PackSpec` here.
pub struct PackSpec {
    pub id: &'static str,
    pub abi: u32,
    pub kind: &'static str,
    pub allow_any_platform: bool,
    pub required_files: &'static [&'static str],
    pub validate_config: fn(&serde_json::Value) -> Result<(), String>,
    pub validate_dir: fn(&Path, &PackManifest) -> Result<(), String>,
    pub on_before_change: fn(),
}

/// Resolved pack directory plus its parsed manifest.
#[derive(Debug, Clone)]
pub struct ResolvedPack {
    pub dir: PathBuf,
    pub manifest: PackManifest,
    pub source: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PackFile {
    pub path: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PackManifest {
    pub id: String,
    pub version: String,
    pub abi: u32,
    pub platform: String,
    #[serde(default)]
    pub name: Option<String>,
    /// General pack kind: "inprocess" | "tool" | "data".
    #[serde(default = "default_kind")]
    pub kind: String,
    /// Module-specific metadata/config (e.g. onnxruntime version, NER threshold).
    #[serde(default)]
    pub config: serde_json::Value,
    pub files: Vec<PackFile>,
}

fn default_kind() -> String {
    "data".to_string()
}

/// Generic status shown in Settings for any registered capability pack.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PackStatus {
    pub id: String,
    pub installed: bool,
    pub version: Option<String>,
    pub source: Option<String>,
    pub pack_dir: Option<String>,
    pub can_remove: bool,
    pub error: Option<String>,
}

/// Result returned by `pack_install` so UIs learn both which pack was installed and the full updated list.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PackInstallResult {
    pub installed: PackStatus,
    pub packs: Vec<PackStatus>,
}

pub fn registered_specs() -> &'static [PackSpec] {
    &[ocr_pack::SPEC, privacy_pack::SPEC]
}

pub fn find_spec(id: &str) -> Option<&'static PackSpec> {
    registered_specs().iter().find(|spec| spec.id == id)
}

pub fn platform_id() -> &'static str {
    #[cfg(target_os = "windows")]
    {
        "windows-x64"
    }
    #[cfg(target_os = "macos")]
    {
        "macos-universal"
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        "unsupported"
    }
}

pub fn user_pack_dir(data_dir: &Path, pack_id: &str) -> PathBuf {
    data_dir.join("packs").join(pack_id)
}

pub fn bundled_pack_dir(bundled_packs_dir: &Path, pack_id: &str) -> PathBuf {
    bundled_packs_dir.join(pack_id)
}

fn now_stamp() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}

pub(crate) fn is_safe_relative(path: &str) -> bool {
    if path.is_empty() || path.starts_with('/') || path.contains('\\') || path.contains(':') {
        return false;
    }
    let candidate = Path::new(path);
    let mut parts = 0usize;
    for component in candidate.components() {
        match component {
            Component::Normal(_) => parts += 1,
            Component::CurDir => {}
            _ => return false,
        }
    }
    parts > 0
}

fn validate_manifest(manifest: &PackManifest, spec: &PackSpec) -> Result<(), String> {
    if manifest.id != spec.id {
        return Err(format!(
            "能力包 ID 不匹配（包={}，期望={}）",
            manifest.id, spec.id
        ));
    }
    if manifest.version.trim().is_empty() {
        return Err("能力包清单缺少版本号".to_string());
    }
    if manifest.abi != spec.abi {
        return Err(format!(
            "能力包格式不兼容（abi={}，需要 {}）",
            manifest.abi, spec.abi
        ));
    }
    let platform = platform_id();
    let platform_ok = (spec.allow_any_platform && manifest.platform == "any")
        || (platform != "unsupported" && manifest.platform == platform);
    if !platform_ok {
        return Err(format!(
            "能力包平台不匹配（包={}，当前={}）",
            manifest.platform, platform
        ));
    }
    if manifest.kind != spec.kind {
        return Err(format!(
            "不支持的能力包类型（包={}，期望={}）",
            manifest.kind, spec.kind
        ));
    }
    if manifest.files.is_empty() {
        return Err("能力包清单没有文件".to_string());
    }
    for file in &manifest.files {
        if !is_safe_relative(&file.path) {
            return Err(format!("能力包包含非法路径: {}", file.path));
        }
        if file.size > MAX_PACK_FILE_BYTES {
            return Err(format!("能力包文件过大: {}", file.path));
        }
        if file.sha256.len() != 64 || !file.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(format!("能力包校验和格式非法: {}", file.path));
        }
    }
    for req in spec.required_files {
        if !manifest.files.iter().any(|f| f.path == *req) {
            return Err(format!("能力包缺少必需文件: {req}"));
        }
    }
    (spec.validate_config)(&manifest.config)?;
    Ok(())
}

fn read_and_validate_pack_dir(dir: &Path, spec: &PackSpec) -> Result<PackManifest, String> {
    let manifest_path = dir.join("manifest.json");
    let meta = fs::metadata(&manifest_path)
        .map_err(|e| format!("读取能力包清单失败: {e}"))?;
    if meta.len() > MAX_MANIFEST_BYTES {
        return Err("能力包清单过大".to_string());
    }
    let bytes = fs::read(&manifest_path).map_err(|e| format!("读取能力包清单失败: {e}"))?;
    let manifest: PackManifest =
        serde_json::from_slice(&bytes).map_err(|e| format!("解析能力包清单失败: {e}"))?;
    validate_manifest(&manifest, spec)?;
    for file in &manifest.files {
        let path = dir.join(&file.path);
        let file_meta = fs::metadata(&path)
            .map_err(|_| format!("能力包文件缺失: {}", file.path))?;
        if !file_meta.is_file() || file_meta.len() != file.size {
            return Err(format!("能力包文件损坏: {}", file.path));
        }
    }
    (spec.validate_dir)(dir, &manifest)?;
    Ok(manifest)
}

fn try_load_pack(dir: &Path, spec: &PackSpec, source: &str) -> Result<ResolvedPack, String> {
    let manifest = read_and_validate_pack_dir(dir, spec)?;
    Ok(ResolvedPack {
        dir: dir.to_path_buf(),
        manifest,
        source: source.to_string(),
    })
}

/// Picks the user-installed pack first, then the bundled pack shipped with the full app build.
pub fn resolve_pack(
    pack_id: &str,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Option<ResolvedPack> {
    resolve_pack_matching(pack_id, data_dir, bundled_packs_dir, |_| true)
}

/// Checks each valid pack in preference order for an optional capability.
pub(crate) fn resolve_pack_matching(
    pack_id: &str,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
    matches: impl Fn(&ResolvedPack) -> bool,
) -> Option<ResolvedPack> {
    let spec = find_spec(pack_id)?;
    let resolve = |dir: PathBuf, source| {
        if !dir.join("manifest.json").is_file() {
            return None;
        }
        try_load_pack(&dir, spec, source).ok().filter(&matches)
    };
    resolve(user_pack_dir(data_dir, pack_id), "user")
        .or_else(|| resolve(bundled_pack_dir(bundled_packs_dir?, pack_id), "bundled"))
}

pub fn status_for(
    pack_id: &str,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<PackStatus, String> {
    let spec = find_spec(pack_id).ok_or_else(|| format!("未知能力包: {pack_id}"))?;
    Ok(status_for_spec(spec, data_dir, bundled_packs_dir))
}

fn status_for_spec(
    spec: &PackSpec,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> PackStatus {
    let user = user_pack_dir(data_dir, spec.id);
    if user.join("manifest.json").is_file() {
        match try_load_pack(&user, spec, "user") {
            Ok(pack) => {
                return PackStatus {
                    id: spec.id.to_string(),
                    installed: true,
                    version: Some(pack.manifest.version),
                    source: Some("user".to_string()),
                    pack_dir: Some(pack.dir.to_string_lossy().to_string()),
                    can_remove: true,
                    error: None,
                };
            }
            Err(err) => {
                return PackStatus {
                    id: spec.id.to_string(),
                    installed: false,
                    version: None,
                    source: None,
                    pack_dir: None,
                    can_remove: true,
                    error: Some(err),
                };
            }
        }
    }
    if let Some(bundled_root) = bundled_packs_dir {
        let bundled = bundled_pack_dir(bundled_root, spec.id);
        if bundled.join("manifest.json").is_file() {
            match try_load_pack(&bundled, spec, "bundled") {
                Ok(pack) => {
                    return PackStatus {
                        id: spec.id.to_string(),
                        installed: true,
                        version: Some(pack.manifest.version),
                        source: Some("bundled".to_string()),
                        pack_dir: Some(pack.dir.to_string_lossy().to_string()),
                        can_remove: false,
                        error: None,
                    };
                }
                Err(err) => {
                    return PackStatus {
                        id: spec.id.to_string(),
                        installed: false,
                        version: None,
                        source: None,
                        pack_dir: None,
                        can_remove: false,
                        error: Some(err),
                    };
                }
            }
        }
    }
    PackStatus {
        id: spec.id.to_string(),
        installed: false,
        version: None,
        source: None,
        pack_dir: None,
        can_remove: false,
        error: None,
    }
}

pub fn list_statuses(data_dir: &Path, bundled_packs_dir: Option<&Path>) -> Vec<PackStatus> {
    registered_specs()
        .iter()
        .map(|spec| status_for_spec(spec, data_dir, bundled_packs_dir))
        .collect()
}

fn is_macos_metadata_entry(rel: &str) -> bool {
    rel.starts_with("__MACOSX/")
        || rel.contains("/__MACOSX/")
        || rel
            .rsplit('/')
            .next()
            .is_some_and(|name| name.starts_with("._"))
}

fn stream_extract_verified(
    reader: &mut dyn Read,
    out_path: &Path,
    expected_size: u64,
    expected_sha256: &str,
    display_path: &str,
) -> Result<(), String> {
    if let Some(parent) = out_path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("创建能力包子目录失败: {e}"))?;
    }
    let mut out = fs::File::create(out_path).map_err(|e| format!("写入能力包文件失败: {e}"))?;
    let mut limited = reader.take(expected_size.saturating_add(1));
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; STREAM_BUF_BYTES];
    let mut total: u64 = 0;
    loop {
        let n = limited
            .read(&mut buf)
            .map_err(|e| format!("读取能力包文件失败: {e}"))?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if total > expected_size {
            return Err(format!("能力包文件大小超出清单声明: {display_path}"));
        }
        hasher.update(&buf[..n]);
        out.write_all(&buf[..n])
            .map_err(|e| format!("写入能力包文件失败: {e}"))?;
    }
    out.flush()
        .map_err(|e| format!("写入能力包文件失败: {e}"))?;
    if total != expected_size {
        return Err(format!("能力包文件大小不符: {display_path}"));
    }
    let digest = hasher.finalize();
    let actual = digest.iter().map(|b| format!("{b:02x}")).collect::<String>();
    if !actual.eq_ignore_ascii_case(expected_sha256) {
        return Err(format!("能力包文件校验失败: {display_path}"));
    }
    Ok(())
}

/// Streams, verifies and atomically installs any registered capability pack zip into `<data_dir>/packs/<id>`.
pub fn install_from_zip(
    data_dir: &Path,
    zip_path: &Path,
    expected_id: Option<&str>,
) -> Result<PackStatus, String> {
    let zip_file = fs::File::open(zip_path).map_err(|e| format!("读取能力包失败: {e}"))?;
    let mut archive =
        ZipArchive::new(zip_file).map_err(|e| format!("能力包不是有效的 zip: {e}"))?;

    // Find manifest.json (preferring shallowest path; ignoring macOS __MACOSX metadata).
    let mut manifest_candidate: Option<(usize, String, usize)> = None;
    let mut names: Vec<Option<String>> = Vec::with_capacity(archive.len());
    for index in 0..archive.len() {
        let file = archive
            .by_index(index)
            .map_err(|e| format!("读取能力包条目失败: {e}"))?;
        let rel = file
            .enclosed_name()
            .map(|p| p.to_string_lossy().replace('\\', "/"));
        if let Some(rel) = &rel {
            if !is_macos_metadata_entry(rel)
                && (rel == "manifest.json" || rel.ends_with("/manifest.json"))
            {
                let prefix = rel
                    .strip_suffix("manifest.json")
                    .unwrap_or("")
                    .to_string();
                let depth = prefix.matches('/').count();
                let replace = manifest_candidate
                    .as_ref()
                    .map(|(_, _, prev_depth)| depth < *prev_depth)
                    .unwrap_or(true);
                if replace {
                    manifest_candidate = Some((index, prefix, depth));
                }
            }
        }
        names.push(rel);
    }
    let Some((manifest_idx, prefix, _)) = manifest_candidate else {
        return Err("能力包缺少 manifest.json".to_string());
    };

    let manifest_bytes = {
        let file = archive
            .by_index(manifest_idx)
            .map_err(|e| format!("读取能力包清单失败: {e}"))?;
        let mut buf = Vec::new();
        let mut limited = file.take(MAX_MANIFEST_BYTES + 1);
        limited
            .read_to_end(&mut buf)
            .map_err(|e| format!("读取能力包清单失败: {e}"))?;
        if buf.len() as u64 > MAX_MANIFEST_BYTES {
            return Err("能力包清单过大".to_string());
        }
        buf
    };
    let manifest: PackManifest =
        serde_json::from_slice(&manifest_bytes).map_err(|e| format!("解析能力包清单失败: {e}"))?;

    if let Some(expected) = expected_id {
        if manifest.id != expected {
            return Err(format!(
                "能力包类型不匹配（包={}，期望={}）",
                manifest.id, expected
            ));
        }
    }
    let Some(spec) = find_spec(&manifest.id) else {
        return Err(format!("不支持的能力包（id={}）", manifest.id));
    };
    validate_manifest(&manifest, spec)?;

    let packs_dir = data_dir.join("packs");
    fs::create_dir_all(&packs_dir).map_err(|e| format!("创建能力包目录失败: {e}"))?;
    let stamp = now_stamp();
    let pack_id = spec.id;
    let staging = packs_dir.join(format!(".{pack_id}.staging-{stamp}"));
    let target = user_pack_dir(data_dir, pack_id);
    let backup = packs_dir.join(format!(".{pack_id}.backup-{stamp}"));
    fs::create_dir_all(&staging).map_err(|e| format!("创建能力包暂存目录失败: {e}"))?;

    let extract_result = (|| -> Result<(), String> {
        fs::write(staging.join("manifest.json"), &manifest_bytes)
            .map_err(|e| format!("写入能力包清单失败: {e}"))?;
        for required in &manifest.files {
            let wanted = format!("{prefix}{}", required.path);
            let Some(index) = names
                .iter()
                .position(|name| name.as_deref() == Some(wanted.as_str()))
            else {
                return Err(format!("能力包缺少文件: {}", required.path));
            };
            let mut file = archive
                .by_index(index)
                .map_err(|e| format!("读取能力包文件失败: {e}"))?;
            let out_path = staging.join(&required.path);
            stream_extract_verified(
                &mut file,
                &out_path,
                required.size,
                &required.sha256,
                &required.path,
            )?;
            #[cfg(unix)]
            if manifest.kind == "tool" && required.path.starts_with("bin/") {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&out_path, fs::Permissions::from_mode(0o755));
            }
        }
        // Validate the staged pack completely BEFORE touching any existing working user pack.
        read_and_validate_pack_dir(&staging, spec)?;
        Ok(())
    })();

    if let Err(err) = extract_result {
        let _ = fs::remove_dir_all(&staging);
        return Err(err);
    }

    let _worker_guard = crate::pack_worker::begin_pack_change();
    (spec.on_before_change)();

    let had_existing = target.exists();
    if had_existing {
        if backup.exists() {
            let _ = fs::remove_dir_all(&backup);
        }
        if let Err(err) = fs::rename(&target, &backup) {
            let _ = fs::remove_dir_all(&staging);
            return Err(format!("备份旧能力包失败: {err}"));
        }
    }
    if let Err(err) = fs::rename(&staging, &target) {
        let _ = fs::remove_dir_all(&staging);
        if had_existing {
            let _ = fs::rename(&backup, &target);
        }
        return Err(format!("安装能力包失败: {err}"));
    }
    if had_existing {
        let _ = fs::remove_dir_all(&backup);
    }

    Ok(status_for_spec(spec, data_dir, None))
}

pub fn remove_user_pack(data_dir: &Path, pack_id: &str) -> Result<(), String> {
    let spec = find_spec(pack_id).ok_or_else(|| format!("未知能力包: {pack_id}"))?;
    let _worker_guard = crate::pack_worker::begin_pack_change();
    (spec.on_before_change)();
    let target = user_pack_dir(data_dir, pack_id);
    if target.exists() {
        fs::remove_dir_all(&target).map_err(|e| format!("移除能力包失败: {e}"))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use zip::write::SimpleFileOptions;
    use zip::ZipWriter;

    fn sha_hex(data: &[u8]) -> String {
        Sha256::digest(data)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect()
    }

    fn make_privacy_pack_zip(
        include_all_required: bool,
        corrupt_size: bool,
        face_model: Option<&[u8]>,
    ) -> Vec<u8> {
        let lib_rel = privacy_pack::runtime_library_rel_path();
        let mut entries: Vec<(&str, Vec<u8>)> = vec![
            ("model/model_int8.onnx", b"onnx-model-stub".to_vec()),
            ("model/tokenizer.json", b"{}".to_vec()),
            ("model/labels.json", b"{\"id2label\":{\"0\":\"O\"}}".to_vec()),
        ];
        if include_all_required {
            entries.push((lib_rel, b"onnx-runtime-stub".to_vec()));
        }
        if let Some(model) = face_model {
            entries.push((privacy_pack::FACE_MODEL_FILE, model.to_vec()));
        }

        let files: Vec<PackFile> = entries
            .iter()
            .map(|(path, data)| PackFile {
                path: (*path).to_string(),
                size: if corrupt_size && *path == "model/model_int8.onnx" {
                    (data.len() as u64).saturating_sub(2)
                } else {
                    data.len() as u64
                },
                sha256: sha_hex(data),
            })
            .collect();

        let manifest = PackManifest {
            id: privacy_pack::PACK_ID.to_string(),
            version: "9.9.9-test".to_string(),
            abi: privacy_pack::PACK_ABI,
            platform: platform_id().to_string(),
            name: Some("AstrLink Guard".to_string()),
            kind: "inprocess".to_string(),
            config: serde_json::json!({ "onnxruntime": "1.23.0", "threshold": 0.8 }),
            files,
        };

        let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
        let options = SimpleFileOptions::default();
        zip.start_file("manifest.json", options).unwrap();
        zip.write_all(serde_json::to_string(&manifest).unwrap().as_bytes())
            .unwrap();
        for (path, data) in &entries {
            zip.start_file(*path, options).unwrap();
            zip.write_all(data).unwrap();
        }
        zip.finish().unwrap().into_inner()
    }

    #[test]
    fn rejects_unsafe_paths_and_platform_mismatch() {
        assert!(is_safe_relative("model/model_int8.onnx"));
        assert!(!is_safe_relative("../evil"));
        assert!(!is_safe_relative("/etc/passwd"));
        assert!(!is_safe_relative("model\\file"));

        let spec = find_spec(privacy_pack::PACK_ID).unwrap();
        let valid_sha = "a".repeat(64);
        let mut manifest = PackManifest {
            id: privacy_pack::PACK_ID.to_string(),
            version: "1.0.0".to_string(),
            abi: privacy_pack::PACK_ABI,
            platform: platform_id().to_string(),
            name: None,
            kind: "inprocess".to_string(),
            config: serde_json::json!({ "threshold": 0.8 }),
            files: vec![
                PackFile { path: "model/model_int8.onnx".into(), size: 1, sha256: valid_sha.clone() },
                PackFile { path: "model/tokenizer.json".into(), size: 1, sha256: valid_sha.clone() },
                PackFile { path: "model/labels.json".into(), size: 1, sha256: valid_sha.clone() },
                PackFile { path: privacy_pack::runtime_library_rel_path().into(), size: 1, sha256: valid_sha },
            ],
        };
        assert!(validate_manifest(&manifest, spec).is_ok());

        manifest.platform = "other-platform".to_string();
        assert!(validate_manifest(&manifest, spec).is_err());

        manifest.platform = platform_id().to_string();
        manifest.config = serde_json::json!({ "threshold": 1.5 });
        assert!(validate_manifest(&manifest, spec).is_err());
    }

    #[test]
    fn installs_lists_and_removes_pack_from_zip() {
        let dir = std::env::temp_dir().join(format!("pinclip_packs_test_{}", now_stamp()));
        fs::create_dir_all(&dir).unwrap();
        let zip_path = dir.join("pack.zip");
        fs::write(&zip_path, make_privacy_pack_zip(true, false, None)).unwrap();

        let st = install_from_zip(&dir, &zip_path, None).unwrap();
        assert_eq!(st.id, privacy_pack::PACK_ID);
        assert!(st.installed);
        assert_eq!(st.version.as_deref(), Some("9.9.9-test"));
        assert_eq!(st.source.as_deref(), Some("user"));

        let list = list_statuses(&dir, None);
        assert_eq!(list.len(), registered_specs().len());
        assert!(list.iter().any(|p| p.id == privacy_pack::PACK_ID && p.installed));

        // Installing an incomplete or size-mismatched zip must fail without clobbering the good pack.
        let bad_zip = dir.join("bad_incomplete.zip");
        fs::write(&bad_zip, make_privacy_pack_zip(false, false, None)).unwrap();
        assert!(install_from_zip(&dir, &bad_zip, None).is_err());

        let bomb_zip = dir.join("bad_size.zip");
        fs::write(&bomb_zip, make_privacy_pack_zip(true, true, None)).unwrap();
        assert!(install_from_zip(&dir, &bomb_zip, None).is_err());

        let still_ok = status_for(privacy_pack::PACK_ID, &dir, None).unwrap();
        assert!(still_ok.installed);

        remove_user_pack(&dir, privacy_pack::PACK_ID).unwrap();
        let st2 = status_for(privacy_pack::PACK_ID, &dir, None).unwrap();
        assert!(!st2.installed);
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn resolves_yunet_from_the_first_pack_that_includes_it() {
        let data_dir = std::env::temp_dir().join(format!("pinclip_face_pack_test_{}", now_stamp()));
        let bundled_root = data_dir.join("bundled");
        let user_dir = user_pack_dir(&data_dir, privacy_pack::PACK_ID);
        let bundled_dir = bundled_pack_dir(&bundled_root, privacy_pack::PACK_ID);
        let old_pack = make_privacy_pack_zip(true, false, None);
        let face_pack = make_privacy_pack_zip(true, false, Some(b"yunet-model-stub"));

        ZipArchive::new(Cursor::new(old_pack))
            .unwrap()
            .extract(&user_dir)
            .unwrap();
        assert!(privacy_pack::resolve_face_pack(&data_dir, Some(&bundled_root)).is_none());

        let mut face_pack = ZipArchive::new(Cursor::new(face_pack)).unwrap();
        face_pack.extract(&bundled_dir).unwrap();
        let ner = privacy_pack::resolve_pack(&data_dir, Some(&bundled_root)).unwrap();
        assert_eq!(ner.dir, user_dir);
        let face = privacy_pack::resolve_face_pack(&data_dir, Some(&bundled_root)).unwrap();
        assert_eq!(face.dir, bundled_dir);

        face_pack.extract(&user_dir).unwrap();
        let face = privacy_pack::resolve_face_pack(&data_dir, Some(&bundled_root)).unwrap();
        assert_eq!(face.dir, user_dir);
        fs::remove_dir_all(data_dir).unwrap();
    }
}
