//! OS-backed storage for the optional saved backup passphrase.
//!
//! macOS stores the secret in the login Keychain; Windows protects it with DPAPI
//! (current-user scope) and keeps the ciphertext blob in the app data dir. No
//! plaintext passphrase is ever written to disk.

use std::path::Path;

#[cfg(target_os = "macos")]
const KEYCHAIN_SERVICE: &str = "com.pinclip.app.backup";
#[cfg(target_os = "macos")]
const KEYCHAIN_ACCOUNT: &str = "backup-passphrase";

#[cfg(target_os = "windows")]
const SECRET_FILE_NAME: &str = "backup_passphrase.bin";

// MARK: - macOS Keychain

#[cfg(target_os = "macos")]
pub fn store_passphrase(_data_dir: &Path, passphrase: &str) -> Result<(), String> {
    security_framework::passwords::set_generic_password(
        KEYCHAIN_SERVICE,
        KEYCHAIN_ACCOUNT,
        passphrase.as_bytes(),
    )
    .map_err(|e| format!("Failed to save passphrase to Keychain: {e:?}"))
}

#[cfg(target_os = "macos")]
pub fn load_passphrase(_data_dir: &Path) -> Result<Option<String>, String> {
    use security_framework::passwords::{generic_password, PasswordOptions};
    match generic_password(PasswordOptions::new_generic_password(
        KEYCHAIN_SERVICE,
        KEYCHAIN_ACCOUNT,
    )) {
        Ok(bytes) => String::from_utf8(bytes)
            .map(Some)
            .map_err(|_| "Saved passphrase in Keychain is not valid UTF-8".to_string()),
        // Missing entry (errSecItemNotFound) or an unavailable keychain: treated as
        // "no saved passphrase" so callers surface a re-enter prompt instead of
        // silently writing an unencrypted backup.
        Err(_) => Ok(None),
    }
}

#[cfg(target_os = "macos")]
pub fn delete_passphrase(_data_dir: &Path) -> Result<(), String> {
    // Best-effort: deleting a missing entry is fine.
    let _ = security_framework::passwords::delete_generic_password(
        KEYCHAIN_SERVICE,
        KEYCHAIN_ACCOUNT,
    );
    Ok(())
}

// MARK: - Windows DPAPI

#[cfg(target_os = "windows")]
pub fn store_passphrase(data_dir: &Path, passphrase: &str) -> Result<(), String> {
    let blob = dpapi_protect(passphrase.as_bytes())?;
    let path = data_dir.join(SECRET_FILE_NAME);
    std::fs::write(&path, blob).map_err(|e| format!("Failed to save passphrase: {e}"))
}

#[cfg(target_os = "windows")]
pub fn load_passphrase(data_dir: &Path) -> Result<Option<String>, String> {
    let path = data_dir.join(SECRET_FILE_NAME);
    let blob = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("Failed to read saved passphrase: {e}")),
    };
    let plain = dpapi_unprotect(&blob)?;
    String::from_utf8(plain)
        .map(Some)
        .map_err(|_| "Saved passphrase is not valid UTF-8".to_string())
}

#[cfg(target_os = "windows")]
pub fn delete_passphrase(data_dir: &Path) -> Result<(), String> {
    let path = data_dir.join(SECRET_FILE_NAME);
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(format!("Failed to delete saved passphrase: {e}")),
    }
}

#[cfg(target_os = "windows")]
fn dpapi_blob(ptr: *mut u8, len: u32) -> windows::Win32::Security::Cryptography::CRYPT_INTEGER_BLOB {
    windows::Win32::Security::Cryptography::CRYPT_INTEGER_BLOB {
        cbData: len,
        pbData: ptr,
    }
}

#[cfg(target_os = "windows")]
fn dpapi_protect(plain: &[u8]) -> Result<Vec<u8>, String> {
    use windows::Win32::Foundation::{LocalFree, HLOCAL};
    use windows::Win32::Security::Cryptography::{CryptProtectData, CRYPTPROTECT_UI_FORBIDDEN};
    let mut input = plain.to_vec();
    let in_blob = dpapi_blob(input.as_mut_ptr(), input.len() as u32);
    let mut out_blob = dpapi_blob(std::ptr::null_mut(), 0);
    unsafe {
        CryptProtectData(
            &in_blob,
            None,
            None,
            None,
            None,
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut out_blob,
        )
        .map_err(|e| format!("Failed to protect passphrase with DPAPI: {e}"))?;
        let result =
            std::slice::from_raw_parts(out_blob.pbData, out_blob.cbData as usize).to_vec();
        let _ = LocalFree(HLOCAL(out_blob.pbData as *mut core::ffi::c_void));
        Ok(result)
    }
}

#[cfg(target_os = "windows")]
fn dpapi_unprotect(blob: &[u8]) -> Result<Vec<u8>, String> {
    use windows::Win32::Foundation::{LocalFree, HLOCAL};
    use windows::Win32::Security::Cryptography::{CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN};
    let mut input = blob.to_vec();
    let in_blob = dpapi_blob(input.as_mut_ptr(), input.len() as u32);
    let mut out_blob = dpapi_blob(std::ptr::null_mut(), 0);
    unsafe {
        CryptUnprotectData(
            &in_blob,
            None,
            None,
            None,
            None,
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut out_blob,
        )
        .map_err(|e| format!("Failed to read saved passphrase (DPAPI): {e}"))?;
        let result =
            std::slice::from_raw_parts(out_blob.pbData, out_blob.cbData as usize).to_vec();
        let _ = LocalFree(HLOCAL(out_blob.pbData as *mut core::ffi::c_void));
        Ok(result)
    }
}

// MARK: - Other platforms

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
pub fn store_passphrase(_data_dir: &Path, _passphrase: &str) -> Result<(), String> {
    Err("Secure passphrase storage is not supported on this platform".to_string())
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
pub fn load_passphrase(_data_dir: &Path) -> Result<Option<String>, String> {
    Ok(None)
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
pub fn delete_passphrase(_data_dir: &Path) -> Result<(), String> {
    Ok(())
}

#[cfg(all(test, target_os = "windows"))]
mod tests {
    use super::*;

    #[test]
    fn dpapi_secret_roundtrip_overwrite_and_delete() {
        let dir = std::env::temp_dir().join(format!(
            "pinclip_secret_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();

        assert_eq!(load_passphrase(&dir).unwrap(), None);
        store_passphrase(&dir, "correct horse").unwrap();
        // Ciphertext on disk must not contain the plaintext.
        let raw = std::fs::read(dir.join(SECRET_FILE_NAME)).unwrap();
        assert!(!raw.windows(13).any(|w| w == b"correct horse"));
        assert_eq!(load_passphrase(&dir).unwrap().as_deref(), Some("correct horse"));

        store_passphrase(&dir, "new secret").unwrap();
        assert_eq!(load_passphrase(&dir).unwrap().as_deref(), Some("new secret"));

        delete_passphrase(&dir).unwrap();
        assert_eq!(load_passphrase(&dir).unwrap(), None);
        // Deleting a missing secret is a no-op.
        delete_passphrase(&dir).unwrap();

        let _ = std::fs::remove_dir_all(&dir);
    }
}
