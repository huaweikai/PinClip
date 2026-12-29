use std::sync::Arc;

use reqwest::Client;
use serde_json::Value;
use tokio::sync::Semaphore;
use tokio::task::JoinSet;

use super::{BatchTranslateOutput, DictionaryEntry, DictionaryPosGroup, TranslateOutput};

const GOOGLE_ENDPOINT: &str = "https://translate.googleapis.com/translate_a/single";

fn should_fetch_dictionary(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.is_empty() || trimmed.contains('\n') || trimmed.chars().count() > 40 {
        return false;
    }
    trimmed.split_whitespace().count() <= 3
}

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

    let mut params: Vec<(&str, &str)> = vec![
        ("client", "gtx"),
        ("sl", sl),
        ("tl", tl),
        ("dt", "t"),
    ];
    if should_fetch_dictionary(text) {
        params.push(("dt", "bd"));
        params.push(("dt", "rm"));
    }
    params.push(("q", text));

    let resp = client
        .get(GOOGLE_ENDPOINT)
        .query(&params)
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
            dictionary: None,
        });
    }

    if texts.len() == 1 {
        let one = translate_one(client, &texts[0], source_lang, target_lang).await?;
        return Ok(BatchTranslateOutput {
            translations: vec![one.translated_text],
            detected_source_lang: one.detected_source_lang,
            dictionary: one.dictionary,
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
        dictionary: None,
    })
}

fn parse_google_response(body: &Value) -> Result<TranslateOutput, String> {
    let segments = body
        .get(0)
        .and_then(|v| v.as_array())
        .ok_or_else(|| "Google 翻译响应格式异常".to_string())?;

    let mut translated = String::new();
    let mut source_phonetic: Option<String> = None;
    let mut target_phonetic: Option<String> = None;

    for seg in segments {
        if let Some(piece) = seg.get(0).and_then(|v| v.as_str()) {
            translated.push_str(piece);
        } else {
            // Trailing `dt=rm` romanization/phonetic tuple: [null, null, target_rm, source_rm]
            if target_phonetic.is_none() {
                target_phonetic = seg
                    .get(2)
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string);
            }
            if source_phonetic.is_none() {
                source_phonetic = seg
                    .get(3)
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string);
            }
        }
    }

    let mut groups: Vec<DictionaryPosGroup> = Vec::new();
    if let Some(dict_arr) = body.get(1).and_then(|v| v.as_array()) {
        for entry in dict_arr {
            let Some(pos) = entry.get(0).and_then(|v| v.as_str()).map(str::trim) else {
                continue;
            };
            if pos.is_empty() {
                continue;
            }
            let terms: Vec<String> = entry
                .get(1)
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .take(8)
                        .map(ToString::to_string)
                        .collect()
                })
                .unwrap_or_default();
            if !terms.is_empty() {
                groups.push(DictionaryPosGroup {
                    pos: pos.to_string(),
                    terms,
                });
            }
        }
    }

    let dictionary = if source_phonetic.is_some() || target_phonetic.is_some() || !groups.is_empty()
    {
        Some(DictionaryEntry {
            phonetic: source_phonetic,
            target_phonetic,
            groups,
        })
    } else {
        None
    };

    let detected = body.get(2).and_then(|v| v.as_str()).map(ToString::to_string);

    Ok(TranslateOutput {
        translated_text: translated,
        detected_source_lang: detected,
        dictionary,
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
        assert!(parsed.dictionary.is_none());
    }

    #[test]
    fn parses_google_dictionary_and_phonetic() {
        let sample = json!([
            [
                ["短暂的", "ephemeral", null, null, 1],
                [null, null, "Duǎnzàn de", "əˈfem(ə)rəl"]
            ],
            [
                ["adjective", ["短暂的", "瞬息的", "朝生暮死的"]],
                ["noun", ["短命事物"]]
            ],
            "en"
        ]);
        let parsed = parse_google_response(&sample).unwrap();
        assert_eq!(parsed.translated_text, "短暂的");
        let dict = parsed.dictionary.expect("dictionary expected");
        assert_eq!(dict.phonetic.as_deref(), Some("əˈfem(ə)rəl"));
        assert_eq!(dict.target_phonetic.as_deref(), Some("Duǎnzàn de"));
        assert_eq!(dict.groups.len(), 2);
        assert_eq!(dict.groups[0].pos, "adjective");
        assert_eq!(dict.groups[0].terms, vec!["短暂的", "瞬息的", "朝生暮死的"]);
    }
}
