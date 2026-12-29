use std::sync::Arc;
use std::time::{Duration, Instant};

use reqwest::Client;
use serde::{Deserialize, Serialize};

use super::{
    detect_local_lang, http_adapter, matched_glossary_entries, resolve_target_lang,
    DictionaryEntry, TranslateExtras, TranslateManager, TranslateRequest, TranslateScene,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateStreamSnapshot {
    pub job_id: u64,
    /// `"streaming"` | `"done"` | `"error"` | `"cancelled"`
    pub status: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detected_source_lang: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved_target_lang: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dictionary: Option<DictionaryEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_id: Option<i64>,
    #[serde(default)]
    pub history_starred: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Default)]
pub(super) struct StreamRuntimeState {
    next_job_id: u64,
    active_job_id: u64,
    snapshot: Option<TranslateStreamSnapshot>,
    abort_handle: Option<tokio::task::AbortHandle>,
}

impl TranslateManager {
    /// Cancels any active streaming translation and frees buffered text immediately.
    pub fn cancel_stream(&self) {
        if let Ok(mut guard) = self.stream_state.lock() {
            if let Some(handle) = guard.abort_handle.take() {
                handle.abort();
            }
            guard.active_job_id = guard.active_job_id.wrapping_add(1);
            guard.snapshot = None;
        }
    }

    pub fn stream_state(&self, job_id: Option<u64>) -> Option<TranslateStreamSnapshot> {
        let guard = self.stream_state.lock().ok()?;
        let snap = guard.snapshot.as_ref()?;
        if let Some(wanted) = job_id {
            if snap.job_id != wanted {
                return None;
            }
        }
        Some(snap.clone())
    }

    /// Starts a non-blocking translation job on `runtime` that streams incremental tokens
    /// for SSE/NDJSON LLM plugins and resolves seamlessly for non-streaming engines as well.
    pub fn start_stream(
        self: &Arc<Self>,
        runtime: &tokio::runtime::Runtime,
        req: TranslateRequest,
        on_update: Arc<dyn Fn() + Send + Sync>,
        on_history: Arc<dyn Fn() + Send + Sync>,
        on_debug: Arc<dyn Fn() + Send + Sync>,
    ) -> Result<u64, String> {
        let trimmed = req.text.trim().to_string();
        if trimmed.is_empty() {
            return Err("请输入待翻译内容".to_string());
        }

        let job_id = {
            let mut guard = self
                .stream_state
                .lock()
                .map_err(|_| "Stream state lock poisoned")?;
            if let Some(handle) = guard.abort_handle.take() {
                handle.abort();
            }
            guard.next_job_id = guard.next_job_id.wrapping_add(1).max(1);
            let id = guard.next_job_id;
            guard.active_job_id = id;
            guard.snapshot = Some(TranslateStreamSnapshot {
                job_id: id,
                status: "streaming".to_string(),
                text: String::new(),
                provider_id: req.provider_id.clone(),
                detected_source_lang: None,
                resolved_target_lang: None,
                fallback_from: None,
                dictionary: None,
                history_id: None,
                history_starred: false,
                error: None,
            });
            id
        };

        let mgr = Arc::clone(self);
        let handle = runtime.spawn(async move {
            mgr.run_stream_job(job_id, req, on_update, on_history, on_debug)
                .await;
        });

        if let Ok(mut guard) = self.stream_state.lock() {
            if guard.active_job_id == job_id {
                guard.abort_handle = Some(handle.abort_handle());
            } else {
                handle.abort();
            }
        }

        Ok(job_id)
    }

    async fn run_stream_job(
        self: Arc<Self>,
        job_id: u64,
        req: TranslateRequest,
        on_update: Arc<dyn Fn() + Send + Sync>,
        on_history: Arc<dyn Fn() + Send + Sync>,
        on_debug: Arc<dyn Fn() + Send + Sync>,
    ) {
        let text = req.text.trim().to_string();
        let primary_provider = match self.resolve_provider_id(req.provider_id.clone()) {
            Ok(id) => id,
            Err(err) => {
                self.finish_stream_error(job_id, err, &on_update);
                return;
            }
        };

        let streaming_custom = {
            self.registry.read().ok().and_then(|reg| {
                let spec = reg.custom_plugins.get(&primary_provider)?.clone();
                if http_adapter::supports_streaming(&spec) {
                    let cfg = reg
                        .state
                        .configs
                        .get(&primary_provider)
                        .cloned()
                        .unwrap_or_default();
                    Some((spec, cfg))
                } else {
                    None
                }
            })
        };

        if let Some((spec, cfg_map)) = streaming_custom {
            let raw_target = req
                .target_lang
                .clone()
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| self.get_default_target_lang());
            let resolved_target = if req.scene == TranslateScene::ExplainCode {
                if raw_target.trim() == "auto" || raw_target.trim().is_empty() {
                    "zh-CN".to_string()
                } else {
                    raw_target.trim().to_string()
                }
            } else {
                resolve_target_lang(&raw_target, &text)
            };
            let detected_local = detect_local_lang(&text).map(str::to_string);
            let extras = TranslateExtras {
                scene: req.scene,
                glossary: matched_glossary_entries(&text, &self.list_glossary()),
            };

            let client = match self.stream_http_client() {
                Ok(c) => c,
                Err(err) => {
                    self.finish_stream_error(job_id, err, &on_update);
                    return;
                }
            };

            let mut last_emit = Instant::now() - Duration::from_secs(1);
            let mut emitted_any = false;
            let mgr_ref = &self;
            let on_update_ref = &on_update;

            let stream_res = http_adapter::translate_one_stream(
                client,
                &spec,
                &cfg_map,
                &text,
                req.source_lang.as_deref(),
                &resolved_target,
                &extras,
                |delta| {
                    if delta.is_empty() {
                        return;
                    }
                    let should_notify = {
                        let Ok(mut guard) = mgr_ref.stream_state.lock() else {
                            return;
                        };
                        if guard.active_job_id != job_id {
                            return;
                        }
                        if let Some(snap) = guard.snapshot.as_mut() {
                            snap.text.push_str(delta);
                            snap.provider_id = Some(primary_provider.clone());
                            snap.detected_source_lang = detected_local.clone();
                            snap.resolved_target_lang = Some(resolved_target.clone());
                        }
                        let first = !emitted_any;
                        emitted_any = true;
                        first || last_emit.elapsed() >= Duration::from_millis(35)
                    };
                    if should_notify {
                        last_emit = Instant::now();
                        on_update_ref();
                    }
                },
            )
            .await;

            if self.is_plugin_debug_logging() {
                on_debug();
            }

            match stream_res {
                Ok(out) => {
                    let detected = out.detected_source_lang.or(detected_local);
                    let (history_id, history_starred) = match self.history.record_now(
                        &text,
                        &out.translated_text,
                        detected.as_deref(),
                        &resolved_target,
                        &primary_provider,
                    ) {
                        Ok((id, starred)) => (Some(id), starred),
                        Err(_) => (None, false),
                    };
                    let committed = self.update_stream_snapshot(job_id, |snap| {
                        snap.status = "done".to_string();
                        snap.text = out.translated_text;
                        snap.provider_id = Some(primary_provider);
                        snap.detected_source_lang = detected;
                        snap.resolved_target_lang = Some(resolved_target);
                        snap.history_id = history_id;
                        snap.history_starred = history_starred;
                        snap.error = None;
                    });
                    if committed {
                        on_history();
                        on_update();
                    }
                    return;
                }
                Err(err) => {
                    // First: if the streaming request failed BEFORE emitting any token (e.g.
                    // an LLM gateway rejected `stream: true` or used a custom response schema),
                    // transparently retry the SAME AI plugin via non-streaming HTTP so any
                    // plugin that passes Settings → Test also works reliably in the popup.
                    let mut final_err = err;
                    if !emitted_any {
                        if let Ok(non_stream_client) = self.http_client() {
                            let retry = http_adapter::translate_one_with_extras(
                                non_stream_client,
                                &spec,
                                &cfg_map,
                                &text,
                                req.source_lang.as_deref(),
                                &resolved_target,
                                &extras,
                            )
                            .await;
                            if self.is_plugin_debug_logging() {
                                on_debug();
                            }
                            match retry {
                                Ok(out) => {
                                    let detected = out.detected_source_lang.or(detected_local);
                                    let (history_id, history_starred) =
                                        match self.history.record_now(
                                            &text,
                                            &out.translated_text,
                                            detected.as_deref(),
                                            &resolved_target,
                                            &primary_provider,
                                        ) {
                                            Ok((id, starred)) => (Some(id), starred),
                                            Err(_) => (None, false),
                                        };
                                    let committed = self.update_stream_snapshot(job_id, |snap| {
                                        snap.status = "done".to_string();
                                        snap.text = out.translated_text;
                                        snap.provider_id = Some(primary_provider);
                                        snap.detected_source_lang = detected;
                                        snap.resolved_target_lang = Some(resolved_target);
                                        snap.history_id = history_id;
                                        snap.history_starred = history_starred;
                                        snap.error = None;
                                    });
                                    if committed {
                                        on_history();
                                        on_update();
                                    }
                                    return;
                                }
                                Err(retry_err) => {
                                    final_err = retry_err;
                                }
                            }
                        }
                    }

                    // If still failed before producing any token and fallback is allowed,
                    // seamlessly fall back to remaining configured engines.
                    let allow_fallback = req.allow_fallback.unwrap_or(true);
                    if !emitted_any && allow_fallback {
                        let candidates = self.fallback_candidates(&primary_provider);
                        if !candidates.is_empty() {
                            let texts = vec![text.clone()];
                            let mut tried = Vec::with_capacity(candidates.len());
                            for candidate_id in candidates {
                                match self
                                    .dispatch_with_auto_flip(
                                        &candidate_id,
                                        &texts,
                                        req.source_lang.as_deref(),
                                        &raw_target,
                                        &text,
                                        &extras,
                                    )
                                    .await
                                {
                                    Ok((batch, fb_target)) => {
                                        let detected = batch.detected_source_lang.or_else(|| {
                                            detect_local_lang(&text).map(str::to_string)
                                        });
                                        let translated_text = batch
                                            .translations
                                            .into_iter()
                                            .next()
                                            .unwrap_or_default();
                                        let (history_id, history_starred) =
                                            match self.history.record_now(
                                                &text,
                                                &translated_text,
                                                detected.as_deref(),
                                                &fb_target,
                                                &candidate_id,
                                            ) {
                                                Ok((id, starred)) => (Some(id), starred),
                                                Err(_) => (None, false),
                                            };
                                        let committed =
                                            self.update_stream_snapshot(job_id, |snap| {
                                                snap.status = "done".to_string();
                                                snap.text = translated_text;
                                                snap.provider_id = Some(candidate_id);
                                                snap.fallback_from = Some(primary_provider.clone());
                                                snap.detected_source_lang = detected;
                                                snap.resolved_target_lang = Some(fb_target);
                                                snap.dictionary = batch.dictionary;
                                                snap.history_id = history_id;
                                                snap.history_starred = history_starred;
                                                snap.error = None;
                                            });
                                        if committed {
                                            on_history();
                                            on_update();
                                        }
                                        return;
                                    }
                                    Err(_) => tried.push(candidate_id),
                                }
                            }
                            let combined = format!(
                                "{final_err}（已尝试备用引擎 {} 均失败）",
                                tried.join("、")
                            );
                            self.finish_stream_error(job_id, combined, &on_update);
                            return;
                        }
                    }
                    self.finish_stream_error(job_id, final_err, &on_update);
                    return;
                }
            }
        }

        // Non-streaming engine (Google Free, Volcengine, DeepLX, etc.): run standard translate path.
        let res = self.translate(req).await;
        if self.is_plugin_debug_logging() {
            on_debug();
        }
        match res {
            Ok(resp) => {
                let committed = self.update_stream_snapshot(job_id, |snap| {
                    snap.status = "done".to_string();
                    snap.text = resp.translated_text;
                    snap.provider_id = Some(resp.provider_id);
                    snap.detected_source_lang = resp.detected_source_lang;
                    snap.resolved_target_lang = Some(resp.resolved_target_lang);
                    snap.fallback_from = resp.fallback_from;
                    snap.dictionary = resp.dictionary;
                    snap.history_id = resp.history_id;
                    snap.history_starred = resp.history_starred;
                    snap.error = None;
                });
                if committed {
                    on_history();
                    on_update();
                }
            }
            Err(err) => {
                self.finish_stream_error(job_id, err, &on_update);
            }
        }
    }

    fn update_stream_snapshot(
        &self,
        job_id: u64,
        mutate: impl FnOnce(&mut TranslateStreamSnapshot),
    ) -> bool {
        let Ok(mut guard) = self.stream_state.lock() else {
            return false;
        };
        if guard.active_job_id != job_id {
            return false;
        }
        if let Some(snap) = guard.snapshot.as_mut() {
            mutate(snap);
            guard.abort_handle = None;
            return true;
        }
        false
    }

    fn finish_stream_error(
        &self,
        job_id: u64,
        err: String,
        on_update: &Arc<dyn Fn() + Send + Sync>,
    ) {
        let committed = self.update_stream_snapshot(job_id, |snap| {
            snap.status = "error".to_string();
            snap.error = Some(err);
        });
        if committed {
            on_update();
        }
    }

    /// Dedicated HTTP client for SSE/NDJSON streaming with no total-body timeout
    /// (individual header and chunk idle timeouts are enforced in `translate_one_stream`),
    /// preventing reasoning/thinking LLMs from being cut off mid-stream.
    fn stream_http_client(&self) -> Result<&Client, String> {
        self.stream_client
            .get_or_init(|| {
                Client::builder()
                    .connect_timeout(Duration::from_secs(15))
                    .user_agent("PinClip/0.1")
                    .pool_idle_timeout(Duration::from_secs(30))
                    .pool_max_idle_per_host(2)
                    .build()
                    .map_err(|e| format!("Failed to create streaming HTTP client: {e}"))
            })
            .as_ref()
            .map_err(Clone::clone)
    }
}
