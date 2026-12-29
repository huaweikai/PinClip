use chrono::Utc;
use hmac::{Hmac, Mac};
use reqwest::Client;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use super::{BatchTranslateOutput, VolcengineConfig};

type HmacSha256 = Hmac<Sha256>;

const VOLC_HOST: &str = "translate.volcengineapi.com";
const VOLC_SERVICE: &str = "translate";
const VOLC_ACTION: &str = "TranslateText";

#[derive(Serialize)]
struct VolcTranslateBody<'a> {
    #[serde(rename = "SourceLanguage", skip_serializing_if = "Option::is_none")]
    source_language: Option<&'a str>,
    #[serde(rename = "TargetLanguage")]
    target_language: &'a str,
    #[serde(rename = "TextList")]
    text_list: &'a [String],
}

#[derive(Deserialize)]
struct VolcApiResponse {
    #[serde(rename = "TranslationList")]
    translation_list: Option<Vec<VolcTranslationItem>>,
    #[serde(rename = "ResponseMetadata")]
    response_metadata: Option<VolcResponseMetadata>,
}

#[derive(Deserialize)]
struct VolcTranslationItem {
    #[serde(rename = "Translation")]
    translation: String,
    #[serde(rename = "DetectedSourceLanguage")]
    detected_source_language: Option<String>,
}

#[derive(Deserialize)]
struct VolcResponseMetadata {
    #[serde(rename = "Error")]
    error: Option<VolcApiError>,
}

#[derive(Deserialize)]
struct VolcApiError {
    #[serde(rename = "Code")]
    code: Option<String>,
    #[serde(rename = "Message")]
    message: Option<String>,
}

fn map_volc_lang(lang: &str) -> &str {
    match lang {
        "zh-CN" | "zh-Hans" | "zh" => "zh",
        "zh-TW" | "zh-Hant" => "zh-Hant",
        other => other,
    }
}

pub async fn translate_batch(
    client: &Client,
    config: &VolcengineConfig,
    texts: &[String],
    source_lang: Option<&str>,
    target_lang: &str,
) -> Result<BatchTranslateOutput, String> {
    if texts.is_empty() {
        return Ok(BatchTranslateOutput {
            translations: Vec::new(),
            detected_source_lang: None,
            dictionary: None,
        });
    }

    let ak = config.access_key_id.trim();
    let sk = config.secret_access_key.trim();
    if ak.is_empty() || sk.is_empty() {
        return Err("请先在设置页配置火山引擎 AccessKey ID 和 SecretAccessKey".to_string());
    }

    let region = if config.region.trim().is_empty() {
        "cn-beijing"
    } else {
        config.region.trim()
    };
    let version = if config.version.trim().is_empty() {
        "2020-06-01"
    } else {
        config.version.trim()
    };

    let src = source_lang
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "auto")
        .map(map_volc_lang);
    let tgt = map_volc_lang(target_lang);

    let payload = VolcTranslateBody {
        source_language: src,
        target_language: tgt,
        text_list: texts,
    };
    let body_json = serde_json::to_string(&payload).map_err(|e| format!("序列化请求失败: {e}"))?;

    let now = Utc::now();
    let x_date = now.format("%Y%m%dT%H%M%SZ").to_string();
    let short_date = now.format("%Y%m%d").to_string();

    let signed = sign_volc_request(ak, sk, region, version, &x_date, &short_date, &body_json)?;
    let url = format!("https://{VOLC_HOST}/?Action={VOLC_ACTION}&Version={version}");

    let resp = client
        .post(&url)
        .header("Host", VOLC_HOST)
        .header("Content-Type", "application/json")
        .header("X-Date", &x_date)
        .header("X-Content-Sha256", &signed.payload_hash)
        .header("Authorization", &signed.authorization)
        .body(body_json)
        .send()
        .await
        .map_err(|e| format!("火山引擎翻译请求失败: {e}"))?;

    let status = resp.status();
    let raw_text = resp
        .text()
        .await
        .map_err(|e| format!("读取火山引擎响应失败: {e}"))?;

    let parsed: VolcApiResponse = serde_json::from_str(&raw_text)
        .map_err(|e| format!("解析火山引擎响应失败 (HTTP {status}): {e}"))?;

    if let Some(err) = parsed.response_metadata.and_then(|m| m.error) {
        let code = err.code.unwrap_or_else(|| "Unknown".to_string());
        let msg = err.message.unwrap_or_else(|| raw_text.clone());
        return Err(format!("火山引擎接口报错 [{code}]: {msg}"));
    }

    if !status.is_success() {
        return Err(format!("火山引擎接口返回异常状态码 {status}: {raw_text}"));
    }

    let list = parsed
        .translation_list
        .ok_or_else(|| "火山引擎响应缺少 TranslationList".to_string())?;

    let detected = super::pick_weighted_detected_lang(
        texts
            .iter()
            .zip(list.iter())
            .map(|(t, item)| (t.chars().count(), item.detected_source_language.clone())),
    );
    let translations = list.into_iter().map(|item| item.translation).collect();

    Ok(BatchTranslateOutput {
        translations,
        detected_source_lang: detected,
        dictionary: None,
    })
}

struct SignedHeadersResult {
    payload_hash: String,
    authorization: String,
}

fn sign_volc_request(
    ak: &str,
    sk: &str,
    region: &str,
    version: &str,
    x_date: &str,
    short_date: &str,
    body_json: &str,
) -> Result<SignedHeadersResult, String> {
    let payload_hash = sha256_hex(body_json.as_bytes());
    let canonical_query = format!("Action={VOLC_ACTION}&Version={version}");
    let signed_headers = "content-type;host;x-content-sha256;x-date";
    let canonical_headers = format!(
        "content-type:application/json\nhost:{VOLC_HOST}\nx-content-sha256:{payload_hash}\nx-date:{x_date}\n"
    );

    let canonical_request = format!(
        "POST\n/\n{canonical_query}\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    );

    let credential_scope = format!("{short_date}/{region}/{VOLC_SERVICE}/request");
    let string_to_sign = format!(
        "HMAC-SHA256\n{x_date}\n{credential_scope}\n{}",
        sha256_hex(canonical_request.as_bytes())
    );

    let k_date = hmac_sha256(sk.as_bytes(), short_date.as_bytes())?;
    let k_region = hmac_sha256(&k_date, region.as_bytes())?;
    let k_service = hmac_sha256(&k_region, VOLC_SERVICE.as_bytes())?;
    let k_signing = hmac_sha256(&k_service, b"request")?;
    let signature = hex_encode(&hmac_sha256(&k_signing, string_to_sign.as_bytes())?);

    let authorization = format!(
        "HMAC-SHA256 Credential={ak}/{credential_scope}, SignedHeaders={signed_headers}, Signature={signature}"
    );

    Ok(SignedHeadersResult {
        payload_hash,
        authorization,
    })
}

fn hmac_sha256(key: &[u8], data: &[u8]) -> Result<Vec<u8>, String> {
    let mut mac =
        HmacSha256::new_from_slice(key).map_err(|e| format!("HMAC 密钥初始化失败: {e}"))?;
    mac.update(data);
    Ok(mac.finalize().into_bytes().to_vec())
}

fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generates_valid_v4_authorization_header() {
        let signed = sign_volc_request(
            "TEST_AK",
            "TEST_SK",
            "cn-beijing",
            "2020-06-01",
            "20250303T043448Z",
            "20250303",
            r#"{"TargetLanguage":"en","TextList":["你好"]}"#,
        )
        .unwrap();

        assert_eq!(signed.payload_hash.len(), 64);
        assert!(signed
            .authorization
            .starts_with("HMAC-SHA256 Credential=TEST_AK/20250303/cn-beijing/translate/request, SignedHeaders=content-type;host;x-content-sha256;x-date, Signature="));
        let sig = signed.authorization.split("Signature=").nth(1).unwrap();
        assert_eq!(sig.len(), 64);
    }
}
