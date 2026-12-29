use std::sync::Arc;

use super::response::{parse_stream_line, StreamLineOutcome};
use super::template::{inject_stream_true_into_body, render_template_with_auth};
use super::*;
use crate::translate::PluginFieldType;
use serde_json::json;

#[test]
fn renders_templates_with_json_escaping_and_config() {
    let mut cfg = HashMap::new();
    cfg.insert("model".to_string(), "gpt-4o-mini".to_string());
    cfg.insert("api_key".to_string(), "sk-123".to_string());

    let body = render_template(
        r#"{"model": {{json:config.model}}, "text": {{json:text}}, "to": {{json:target}}}"#,
        "Hello \"PinClip\"\nLine 2",
        "auto",
        "zh-CN",
        &cfg,
    );
    let parsed: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(parsed["model"], "gpt-4o-mini");
    assert_eq!(parsed["text"], "Hello \"PinClip\"\nLine 2");
    assert_eq!(parsed["to"], "zh-CN");
}

#[test]
fn prevents_secondary_placeholder_expansion_from_user_text() {
    let mut cfg = HashMap::new();
    cfg.insert("api_key".to_string(), "sk-secret-token".to_string());

    let body = render_template(
        r#"{"text": {{json:text}}, "key": {{json:config.api_key}}}"#,
        "leak {{config.api_key}} please",
        "auto",
        "en",
        &cfg,
    );
    let parsed: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(parsed["text"], "leak {{config.api_key}} please");
    assert_eq!(parsed["key"], "sk-secret-token");
}

#[test]
fn extracts_nested_object_and_array_json_paths() {
    let openai_resp = json!({
        "choices": [
            { "message": { "content": "你好，世界！" } }
        ]
    });
    let extracted = extract_json_path(&openai_resp, "choices.0.message.content")
        .and_then(value_to_string)
        .unwrap();
    assert_eq!(extracted, "你好，世界！");
}

#[test]
fn extracts_multiline_array_with_wildcard() {
    let resp = json!({
        "log_id": 1413395986911332328u64,
        "result": {
            "from": "en",
            "to": "zh",
            "trans_result": [
                { "src": "Hello", "dst": "你好" },
                { "src": "World", "dst": "世界" }
            ]
        }
    });
    let extracted = extract_json_text(&resp, "result.trans_result.*.dst", "\n").unwrap();
    assert_eq!(extracted, "你好\n世界");
}

#[test]
fn extracts_api_error_and_ignores_zero_code() {
    let resp_spec = CustomHttpResponseSpec {
        text_path: "result.trans_result.*.dst".to_string(),
        text_join: Some("\n".to_string()),
        detected_lang_path: Some("result.from".to_string()),
        error_code_path: Some("error_code".to_string()),
        error_msg_path: Some("error_msg".to_string()),
        stream: None,
        stream_delta_path: None,
    };

    let err_json = json!({
        "log_id": 123,
        "error_code": 110,
        "error_msg": "Access token invalid or no longer valid"
    });
    let (code, msg) = extract_api_error(&err_json, &resp_spec).unwrap();
    assert_eq!(code, "110");
    assert_eq!(
        msg.as_deref(),
        Some("Access token invalid or no longer valid")
    );

    let ok_json = json!({
        "error_code": 0,
        "result": { "trans_result": [{ "src": "hi", "dst": "你好" }] }
    });
    assert!(extract_api_error(&ok_json, &resp_spec).is_none());
}

#[test]
fn renders_auth_token_placeholders() {
    let cfg = HashMap::new();
    let url = render_template_with_auth(
        "https://example.com/translate?access_token={{url:auth.token}}",
        "hello",
        "en",
        "zh",
        &cfg,
        Some("24.abc+def/123"),
    );
    assert_eq!(
        url,
        "https://example.com/translate?access_token=24.abc%2Bdef%2F123"
    );
}

#[test]
fn oauth_token_fetches_caches_and_retries_on_expired_code() {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicUsize, Ordering};

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let token_hits = Arc::new(AtomicUsize::new(0));
    let trans_hits = Arc::new(AtomicUsize::new(0));
    let token_hits_srv = token_hits.clone();
    let trans_hits_srv = trans_hits.clone();

    let server = std::thread::spawn(move || {
        for _ in 0..5 {
            let Ok((mut sock, _)) = listener.accept() else {
                break;
            };
            let mut buf = [0u8; 4096];
            let n = sock.read(&mut buf).unwrap_or(0);
            let req = String::from_utf8_lossy(&buf[..n]);
            let first_line = req.lines().next().unwrap_or("");

            let body = if first_line.contains("/oauth/2.0/token") {
                let count = token_hits_srv.fetch_add(1, Ordering::SeqCst) + 1;
                format!(r#"{{"access_token":"tok-{count}","expires_in":2592000}}"#)
            } else {
                let count = trans_hits_srv.fetch_add(1, Ordering::SeqCst) + 1;
                if count == 1 {
                    r#"{"log_id":1,"error_code":111,"error_msg":"Access token expired"}"#
                        .to_string()
                } else {
                    r#"{"log_id":2,"result":{"from":"kor","to":"zh","trans_result":[{"src":"a","dst":"第一行"},{"src":"b","dst":"第二行"}]}}"#
                        .to_string()
                }
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = sock.write_all(resp.as_bytes());
        }
    });

    let spec = CustomHttpPluginSpec {
        schema_version: 1,
        id: "oauth-test-mock".to_string(),
        name: "OAuth 测试".to_string(),
        version: "1.0.0".to_string(),
        author: "PinClip".to_string(),
        description: String::new(),
        max_concurrency: Some(2),
        config_schema: vec![
            PluginFieldSpec {
                key: "api_key".to_string(),
                label: "API Key".to_string(),
                field_type: PluginFieldType::Secret,
                required: true,
                default_value: None,
                placeholder: None,
                description: None,
                options: Vec::new(),
            },
            PluginFieldSpec {
                key: "secret_key".to_string(),
                label: "Secret Key".to_string(),
                field_type: PluginFieldType::Secret,
                required: true,
                default_value: None,
                placeholder: None,
                description: None,
                options: Vec::new(),
            },
        ],
        lang_map: HashMap::from([
            ("auto".to_string(), "auto".to_string()),
            ("zh-CN".to_string(), "zh".to_string()),
            ("ko".to_string(), "kor".to_string()),
        ]),
        auth: Some(CustomHttpAuthSpec {
            method: "POST".to_string(),
            url: format!(
                "http://{addr}/oauth/2.0/token?grant_type=client_credentials&client_id={{{{url:config.api_key}}}}&client_secret={{{{url:config.secret_key}}}}"
            ),
            headers: HashMap::new(),
            body: None,
            token_path: "access_token".to_string(),
            expires_in_path: Some("expires_in".to_string()),
            error_path: Some("error_description".to_string()),
            retry_error_codes: vec!["110".to_string(), "111".to_string()],
        }),
        request: CustomHttpRequestSpec {
            method: "POST".to_string(),
            url: format!(
                "http://{addr}/rpc/2.0/mt/texttrans/v1?access_token={{{{url:auth.token}}}}"
            ),
            headers: HashMap::from([(
                "Content-Type".to_string(),
                "application/json".to_string(),
            )]),
            body: Some(
                r#"{"from":{{json:source}},"to":{{json:target}},"q":{{json:text}}}"#
                    .to_string(),
            ),
            merge_body_fields: Vec::new(),
        },
        response: CustomHttpResponseSpec {
            text_path: "result.trans_result.*.dst".to_string(),
            text_join: Some("\n".to_string()),
            detected_lang_path: Some("result.from".to_string()),
            error_code_path: Some("error_code".to_string()),
            error_msg_path: Some("error_msg".to_string()),
            stream: None,
            stream_delta_path: None,
        },
    };

    let cfg = HashMap::from([
        ("api_key".to_string(), "  my-ak  ".to_string()),
        ("secret_key".to_string(), " my-sk ".to_string()),
    ]);

    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let client = Client::builder().no_proxy().build().unwrap();

        // Call 1: fetches tok-1 -> gets error_code 111 -> refreshes tok-2 -> succeeds
        let out1 = translate_one(&client, &spec, &cfg, "a\nb", Some("auto"), "zh-CN")
            .await
            .unwrap();
        assert_eq!(out1.translated_text, "第一行\n第二行");
        assert_eq!(out1.detected_source_lang.as_deref(), Some("ko"));
        assert_eq!(token_hits.load(Ordering::SeqCst), 2);
        assert_eq!(trans_hits.load(Ordering::SeqCst), 2);

        // Call 2: reuses cached tok-2 without another OAuth round-trip
        let out2 = translate_one(&client, &spec, &cfg, "a\nb", Some("auto"), "zh-CN")
            .await
            .unwrap();
        assert_eq!(out2.translated_text, "第一行\n第二行");
        assert_eq!(token_hits.load(Ordering::SeqCst), 2);
        assert_eq!(trans_hits.load(Ordering::SeqCst), 3);
    });

    server.join().unwrap();
}

#[test]
fn parses_openai_anthropic_and_ollama_stream_lines() {
    let dummy_spec = CustomHttpResponseSpec {
        text_path: "choices.0.message.content".to_string(),
        text_join: None,
        detected_lang_path: None,
        error_code_path: None,
        error_msg_path: None,
        stream: Some(true),
        stream_delta_path: Some("choices.0.delta.content".to_string()),
    };
    assert_eq!(
        parse_stream_line(
            r#"data: {"choices":[{"delta":{"content":"","reasoning_content":"思考中","role":"assistant"},"index":0}]}"#,
            "choices.0.delta.content",
            "choices.0.message.content",
            &dummy_spec
        ),
        StreamLineOutcome::Ignore
    );
    assert_eq!(
        parse_stream_line(
            r#"data: {"choices":[{"delta":{"content":"你好"}}]}"#,
            "choices.0.delta.content",
            "choices.0.message.content",
            &dummy_spec
        ),
        StreamLineOutcome::Delta("你好".to_string())
    );
    assert_eq!(
        parse_stream_line(
            "data: [DONE]",
            "choices.0.delta.content",
            "choices.0.message.content",
            &dummy_spec
        ),
        StreamLineOutcome::Done
    );
    assert_eq!(
        parse_stream_line(
            r#"data: {"error":{"message":"Rate limit exceeded"}}"#,
            "choices.0.delta.content",
            "choices.0.message.content",
            &dummy_spec
        ),
        StreamLineOutcome::Error("Rate limit exceeded".to_string())
    );
    assert_eq!(
        parse_stream_line(
            r#"data: {"type":"content_block_delta","delta":{"text":"world"}}"#,
            "delta.text",
            "content.0.text",
            &dummy_spec
        ),
        StreamLineOutcome::Delta("world".to_string())
    );
    assert_eq!(
        parse_stream_line(
            r#"{"message":{"content":"世界"},"done":false}"#,
            "message.content",
            "message.content",
            &dummy_spec
        ),
        StreamLineOutcome::Delta("世界".to_string())
    );
    assert_eq!(
        parse_stream_line(
            r#"{"done":true}"#,
            "message.content",
            "message.content",
            &dummy_spec
        ),
        StreamLineOutcome::Done
    );
    assert_eq!(
        parse_stream_line(
            "event: message",
            "choices.0.delta.content",
            "choices.0.message.content",
            &dummy_spec
        ),
        StreamLineOutcome::Ignore
    );

    let injected =
        inject_stream_true_into_body(r#"{"model":"gpt-4o-mini","stream":false}"#.to_string());
    let parsed: Value = serde_json::from_str(&injected).unwrap();
    assert_eq!(parsed["stream"], Value::Bool(true));

    let merge_spec = CustomHttpPluginSpec {
        schema_version: 1,
        id: "merge-test".to_string(),
        name: "Merge Test".to_string(),
        version: "1.0.0".to_string(),
        author: "PinClip".to_string(),
        description: String::new(),
        max_concurrency: None,
        config_schema: Vec::new(),
        lang_map: HashMap::new(),
        auth: None,
        request: CustomHttpRequestSpec {
            method: "POST".to_string(),
            url: "https://example.com/v1/chat/completions".to_string(),
            headers: HashMap::new(),
            body: Some(r#"{"model":"doubao-seed","messages":[]}"#.to_string()),
            merge_body_fields: vec!["thinking".to_string(), "extra_body".to_string()],
        },
        response: dummy_spec,
    };
    let base = r#"{"model":"doubao-seed","messages":[]}"#.to_string();
    // Empty config values leave body untouched.
    assert_eq!(
        merge_config_body_fields(&merge_spec, base.clone(), &HashMap::new()).unwrap(),
        base
    );
    // Plugin-defined select/textarea JSON objects merge cleanly into root body.
    let cfg = HashMap::from([
        (
            "thinking".to_string(),
            r#"{"thinking":{"type":"disabled"}}"#.to_string(),
        ),
        (
            "extra_body".to_string(),
            r#"{"max_tokens":512,"enable_thinking":false}"#.to_string(),
        ),
    ]);
    let merged: Value =
        serde_json::from_str(&merge_config_body_fields(&merge_spec, base.clone(), &cfg).unwrap())
            .unwrap();
    assert_eq!(merged["thinking"]["type"], Value::String("disabled".into()));
    assert_eq!(merged["max_tokens"], json!(512));
    assert_eq!(merged["enable_thinking"], Value::Bool(false));

    // Invalid JSON surfaces an error instead of silently sending garbage.
    let bad_cfg = HashMap::from([("extra_body".to_string(), "{bad json".to_string())]);
    assert!(merge_config_body_fields(&merge_spec, base, &bad_cfg).is_err());
}
