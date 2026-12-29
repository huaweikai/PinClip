use pinclip_core::{dev_tools, diff, qr_gen};
use serde::Deserialize;
use serde_json::{json, Value};

use super::parse_payload;

pub(super) fn dev_inspect_text(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        text: String,
    }
    let req: Req = parse_payload(payload)?;
    Ok(json!(dev_tools::inspect_text(&req.text)))
}

pub(super) fn dev_identifier_cases(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        text: String,
    }
    let req: Req = parse_payload(payload)?;
    Ok(json!(dev_tools::generate_identifier_cases(&req.text)))
}

pub(super) fn dev_diff(action: &str, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        left: String,
        right: String,
        #[serde(default = "default_true")]
        semantic_json: bool,
    }
    fn default_true() -> bool {
        true
    }
    let req: Req = parse_payload(payload)?;
    if action == "dev_diff_patch" {
        Ok(Value::String(diff::diff_patch(
            &req.left,
            &req.right,
            req.semantic_json,
        )?))
    } else {
        Ok(json!(diff::diff_texts(
            &req.left,
            &req.right,
            req.semantic_json
        )?))
    }
}

pub(super) fn dev_generate_qr_png(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        text: String,
        #[serde(default)]
        size: Option<u32>,
    }
    let req: Req = parse_payload(payload)?;
    let generated = qr_gen::generate_qr_temp_png(&req.text, req.size)?;
    Ok(json!(generated))
}
