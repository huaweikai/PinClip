# PinClip Translator Plugin Adapter Specification (v1)

PinClip supports declarative HTTP/JSON translator plugins without bundling an extra runtime. Any custom plugin works automatically for **text translation**, **selection shortcut translation**, and **screenshot image-overlay batch translation**.

## Where Plugins Live

Drop any `<plugin-id>.json` file into PinClip's plugins directory (click **Settings → Plugins → Plugins Folder** to open it), or click **Add Plugin** directly inside Settings.

- **macOS**: `~/Library/Application Support/com.pinclip.app/plugins/`
- **Windows**: `%APPDATA%\com.pinclip.app\plugins\`

User-configured values (such as API keys) are stored separately in `plugin_state.json` (`0600` permissions on Unix) so plugin definitions can be shared safely without leaking secrets.

## JSON Schema (`schema_version: 1`)

```json
{
  "schema_version": 1,
  "id": "openai-compat",
  "name": "OpenAI / DeepSeek",
  "version": "1.0.0",
  "author": "YourName",
  "description": "OpenAI-compatible Chat Completions translator",
  "config_schema": [
    {
      "key": "base_url",
      "label": "API Base URL",
      "field_type": "text",
      "required": true,
      "default_value": "https://api.openai.com/v1/chat/completions",
      "placeholder": "https://api.deepseek.com/v1/chat/completions"
    },
    {
      "key": "api_key",
      "label": "API Key",
      "field_type": "secret",
      "required": true,
      "placeholder": "sk-..."
    },
    {
      "key": "model",
      "label": "Model",
      "field_type": "text",
      "required": true,
      "default_value": "gpt-4o-mini"
    }
  ],
  "lang_map": {
    "zh-CN": "Simplified Chinese",
    "en": "English",
    "ja": "Japanese",
    "ko": "Korean"
  },
  "request": {
    "method": "POST",
    "url": "{{config.base_url}}",
    "headers": {
      "Content-Type": "application/json",
      "Authorization": "Bearer {{config.api_key}}"
    },
    "body": "{\"model\":{{json:config.model}},\"messages\":[{\"role\":\"system\",\"content\":\"Translate into {{target}}. Output only the translation.\"},{\"role\":\"user\",\"content\":{{json:text}}}]}"
  },
  "response": {
    "text_path": "choices.0.message.content",
    "detected_lang_path": null
  }
}
```

## Field Reference

| Field | Required | Description |
| :--- | :---: | :--- |
| `id` | Yes | Lowercase identifier (`a-z`, `0-9`, `-`, `_`). Cannot collide with built-in IDs (`google-free`, `volcengine`). |
| `name` | Yes | Display name shown in Settings and the Translate window. |
| `max_concurrency` | No | Max concurrent requests during batch/image translation (`1..=10`, default `5`). |
| `config_schema` | No | Array of `{ key, label, field_type ("text" \| "secret" \| "select" \| "textarea" \| "boolean"), required, default_value, placeholder, description, options: [{ label, value }] }`. PinClip dynamically renders the plugin configuration modal from this schema. |
| `lang_map` | No | Maps PinClip's canonical codes (`auto`, `zh-CN`, `zh-TW`, `en`, `ja`, `ko`, `fr`, `de`, etc.) to the target API's language codes. |
| `auth` | No | Optional OAuth 2.0 / token-exchange block `{ method, url, headers, body, token_path, expires_in_path, error_path, retry_error_codes }`. PinClip fetches and caches the token in memory (exposing `{{auth.token}}` / `{{url:auth.token}}` / `{{json:auth.token}}`) and refreshes + retries once on HTTP 401 or a matching `retry_error_codes` value. |
| `request.method` | No | `POST` (default), `GET`, or `PUT`. |
| `request.url` | Yes | Must start with `http://` or `https://`. Supports template placeholders. |
| `request.headers` | No | Key-value headers supporting template placeholders. Empty rendered values are omitted. |
| `request.body` | No | String body template supporting template placeholders. |
| `response.text_path` | No | Dot/index path into the JSON response (e.g., `choices.0.message.content`, `data`, `result.trans_result.*.dst`). Supports `*` array wildcards to join multi-segment results. Leave empty to use raw response text. |
| `response.text_join` | No | Separator used when `response.text_path` contains `*` (defaults to `"\n"`). |
| `response.detected_lang_path` | No | Optional dot/index path for detected source language. |
| `response.error_code_path` | No | Optional JSON path to an API-level error code (non-empty and non-`"0"` fails even on HTTP 200). |
| `response.error_msg_path` | No | Optional JSON path to an API-level error message. |

## Template Placeholders

- `{{text}}` / `{{json:text}}` / `{{url:text}}` — Raw, JSON-escaped string literal (with quotes), or URL-encoded source text
- `{{source}}` / `{{json:source}}` — Source language (after `lang_map`)
- `{{target}}` / `{{json:target}}` — Target language (after `lang_map`)
- `{{config.<key>}}` / `{{json:config.<key>}}` / `{{url:config.<key>}}` — Value from user's plugin configuration (falls back to `default_value`)
- `{{auth.token}}` / `{{json:auth.token}}` / `{{url:auth.token}}` — Cached token fetched via the optional `auth` block
