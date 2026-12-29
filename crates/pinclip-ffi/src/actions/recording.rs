use std::path::Path;

use pinclip_core::recorder;
use serde::Deserialize;
use serde_json::{json, Value};

use super::{default_true, parse_payload};

pub(super) fn recorder_status(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize, Default)]
    struct Req {
        #[serde(default)]
        helper_dir: Option<String>,
    }
    let req: Req = parse_payload(payload).unwrap_or_default();
    let helper = req
        .helper_dir
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(Path::new);
    Ok(json!(recorder::status(helper)))
}

pub(super) fn recorder_start(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        x: i32,
        y: i32,
        width: u32,
        height: u32,
        #[serde(default = "default_mp4")]
        format: String,
        #[serde(default)]
        fps: Option<u32>,
        #[serde(default)]
        output_dir: Option<String>,
        #[serde(default)]
        scale: Option<f64>,
        #[serde(default)]
        max_edge: Option<u32>,
        #[serde(default = "default_true")]
        show_cursor: bool,
        #[serde(default)]
        helper_dir: Option<String>,
    }
    fn default_mp4() -> String {
        "mp4".to_string()
    }
    let req: Req = parse_payload(payload)?;
    let helper = req
        .helper_dir
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(Path::new);
    let params = recorder::RecorderStartParams {
        x: req.x,
        y: req.y,
        width: req.width,
        height: req.height,
        format: req.format,
        fps: req.fps,
        output_dir: req.output_dir,
        scale: req.scale,
        max_edge: req.max_edge,
        show_cursor: req.show_cursor,
    };
    let status = recorder::start(&params, helper)?;
    Ok(json!(status))
}

pub(super) fn recorder_stop() -> Result<Value, String> {
    let result = recorder::stop()?;
    Ok(json!(result))
}

pub(super) fn recorder_cancel() -> Result<Value, String> {
    recorder::cancel_active();
    Ok(Value::Null)
}
