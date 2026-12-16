use std::sync::Arc;

use reqwest::Client;
use serde_json::Value;
use tokio::sync::Semaphore;
use tokio::task::JoinSet;

use super::{BatchTranslateOutput, TranslateOutput};

const GOOGLE_ENDPOINT: &str = "https://translate.googleapis.com/translate_a/single";

fn map_google_lang(lang: &str) -> &str {
    match lang {
        "zh" | "zh-Hans" | "zh-CN" => "zh-CN",
        "zh-Hant" | "zh-TW" => "zh-TW",
        "" | "auto" => "auto",
        other => other,
    }
}

pub async fn translate_one(
    client: &Client,
    text: &str,
    source_lang: Option<&str>,
    target_lang: &str,
) -> Result<TranslateOutput, String> {
    let sl = map_google_lang(source_lang.unwrap_or("auto"));
    let tl = map_google_lang(target_lang);

    let resp = client
        .get(GOOGLE_ENDPOINT)
        .query(&[
            ("client", "gtx"),
            ("sl", sl),
            ("tl", tl),
            ("dt", "t"),
            ("q", text),
        ])
        .send()
        .await
        .map_err(|e| format!("Google 翻译请求失败: {e}"))?;

    if !resp.status().is_success() {
        return Err(format!("Google 翻译返回状态码: {}", resp.status()));
    }

    let body: Value = resp
        .json()
        .await
        .map_err(|e| format!("解析 Google 翻译响应失败: {e}"))?;

    parse_google_response(&body)
}

pub async fn translate_batch(
    client: &Client,
    texts: &[String],
    source_lang: Option<&str>,
    target_lang: &str,
) -> Result<BatchTranslateOutput, String> {
    if texts.is_empty() {
        return Ok(BatchTranslateOutput {
            translations: Vec::new(),
            detected_source_lang: None,
        });
    }

    if texts.len() == 1 {
        let one = translate_one(client, &texts[0], source_lang, target_lang).await?;
        return Ok(BatchTranslateOutput {
            translations: vec![one.translated_text],
            detected_source_lang: one.detected_source_lang,
        });
    }

    let sem = Arc::new(Semaphore::new(6));
    let mut join_set = JoinSet::new();
    let sl = source_lang.map(ToString::to_string);
    let tl = target_lang.to_string();

    for (idx, text) in texts.iter().cloned().enumerate() {
        let client = client.clone();
        let sem = sem.clone();
        let sl = sl.clone();
        let tl = tl.clone();

        join_set.spawn(async move {
            let _permit = sem
                .acquire_owned()
                .await
                .map_err(|e| format!("并发控制异常: {e}"))?;
            let out = translate_one(&client, &text, sl.as_deref(), &tl).await?;
            Ok::<(usize, TranslateOutput), String>((idx, out))
        });
    }

    let mut results = vec![String::new(); texts.len()];
    let mut detected_samples: Vec<(usize, Option<String>)> = Vec::with_capacity(texts.len());

    while let Some(joined) = join_set.join_next().await {
        let (idx, out) = joined.map_err(|e| format!("翻译任务异常: {e}"))??;
        let weight = texts.get(idx).map(|s| s.chars().count()).unwrap_or(1);
        detected_samples.push((weight, out.detected_source_lang));
        results[idx] = out.translated_text;
    }

    let detected_lang = super::pick_weighted_detected_lang(detected_samples);

    Ok(BatchTranslateOutput {
        translations: results,
        detected_source_lang: detected_lang,
    })
}

fn parse_google_response(body: &Value) -> Result<TranslateOutput, String> {
    let segments = body
        .get(0)
        .and_then(|v| v.as_array())
        .ok_or_else(|| "Google 翻译响应格式异常".to_string())?;

    let mut translated = String::new();
    for seg in segments {
        if let Some(piece) = seg.get(0).and_then(|v| v.as_str()) {
            translated.push_str(piece);
        }
    }

    let detected = body.get(2).and_then(|v| v.as_str()).map(ToString::to_string);

    Ok(TranslateOutput {
        translated_text: translated,
        detected_source_lang: detected,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_multi_segment_google_response() {
        let sample = json!([
            [
                ["你好，", "Hello, ", null, null, 1],
                ["世界！", "world!", null, null, 1]
            ],
            null,
            "en"
        ]);
        let parsed = parse_google_response(&sample).unwrap();
        assert_eq!(parsed.translated_text, "你好，世界！");
        assert_eq!(parsed.detected_source_lang.as_deref(), Some("en"));
    }
}
