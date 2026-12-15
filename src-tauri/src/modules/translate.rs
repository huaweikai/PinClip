use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslatorPluginMeta {
    pub id: String,
    pub name: String,
    pub description: String,
    pub requires_api_key: bool,
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateRequest {
    pub text: String,
    pub source_lang: Option<String>,
    pub target_lang: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateResponse {
    pub provider_id: String,
    pub translated_text: String,
    pub detected_source_lang: Option<String>,
}

/// Unified pluggable translation provider trait.
/// Built-in plugins (Google Free, Volcengine TranslateText) and future
/// custom HTTP/JSON providers implement this contract.
pub trait TranslatorProvider: Send + Sync {
    fn meta(&self) -> TranslatorPluginMeta;
    fn translate(&self, req: &TranslateRequest) -> Result<TranslateResponse, String>;
}

pub fn builtin_plugins() -> Vec<TranslatorPluginMeta> {
    vec![
        TranslatorPluginMeta {
            id: "google-free".to_string(),
            name: "Google 翻译 (免费)".to_string(),
            description: "开箱即用，无需 API Key".to_string(),
            requires_api_key: false,
            enabled: true,
        },
        TranslatorPluginMeta {
            id: "volcengine".to_string(),
            name: "火山引擎机器翻译".to_string(),
            description: "官方 TranslateText 接口（HMAC-SHA256 签名）".to_string(),
            requires_api_key: true,
            enabled: false,
        },
    ]
}
