import Foundation

struct PluginTemplateItem: Identifiable {
    let id: String
    let name: String
    let description: String
    let specJson: String
}

enum PluginTemplates {
    static let presets: [PluginTemplateItem] = [
        PluginTemplateItem(
            id: "openai-compatible",
            name: "OpenAI / DeepSeek",
            description: "Compatible with OpenAI, DeepSeek, Groq, Moonshot, SiliconFlow, etc.",
            specJson: """
            {
              "schema_version": 1,
              "id": "openai-compatible",
              "name": "OpenAI / DeepSeek 翻译",
              "version": "1.0.0",
              "author": "PinClip",
              "description": "兼容 OpenAI Chat Completions 接口的大模型翻译",
              "config_schema": [
                { "key": "base_url", "label": "API Base URL", "field_type": "text", "required": true, "default_value": "https://api.openai.com/v1" },
                { "key": "api_key", "label": "API Key", "field_type": "secret", "required": true, "placeholder": "sk-..." },
                { "key": "model", "label": "Model", "field_type": "text", "required": true, "default_value": "gpt-4o-mini" },
                { "key": "system_prompt", "label": "System Prompt", "field_type": "textarea", "required": false, "default_value": "You are a professional translator. Translate the user text directly into {{target}} without explanations." }
              ],
              "lang_map": { "zh-CN": "Simplified Chinese", "en": "English", "ja": "Japanese", "ko": "Korean" },
              "request": {
                "method": "POST",
                "url": "{{config.base_url}}/chat/completions",
                "headers": {
                  "Content-Type": "application/json",
                  "Authorization": "Bearer {{config.api_key}}"
                },
                "body": "{\\"model\\":{{json:config.model}},\\"temperature\\":0.1,\\"messages\\":[{\\"role\\":\\"system\\",\\"content\\":{{json:config.system_prompt}}},{\\"role\\":\\"user\\",\\"content\\":{{json:text}}}]}"
              },
              "response": { "text_path": "choices.0.message.content" }
            }
            """
        ),
        PluginTemplateItem(
            id: "ollama-local",
            name: "Ollama (Local)",
            description: "Local Ollama offline translation at http://127.0.0.1:11434",
            specJson: """
            {
              "schema_version": 1,
              "id": "ollama-local",
              "name": "Ollama 本地翻译",
              "version": "1.0.0",
              "author": "PinClip",
              "description": "本地运行的 Ollama 离线翻译",
              "config_schema": [
                { "key": "base_url", "label": "Ollama URL", "field_type": "text", "required": true, "default_value": "http://127.0.0.1:11434" },
                { "key": "model", "label": "Model", "field_type": "text", "required": true, "default_value": "qwen2.5:7b" }
              ],
              "lang_map": { "zh-CN": "Simplified Chinese", "en": "English", "ja": "Japanese", "ko": "Korean" },
              "request": {
                "method": "POST",
                "url": "{{config.base_url}}/api/chat",
                "headers": { "Content-Type": "application/json" },
                "body": "{\\"model\\":{{json:config.model}},\\"stream\\":false,\\"messages\\":[{\\"role\\":\\"system\\",\\"content\\":\\"Translate directly into {{target}}. Output translation only.\\"},{\\"role\\":\\"user\\",\\"content\\":{{json:text}}}]}"
              },
              "response": { "text_path": "message.content" }
            }
            """
        ),
        PluginTemplateItem(
            id: "deeplx-custom",
            name: "DeepLX",
            description: "Self-hosted DeepLX HTTP endpoint",
            specJson: """
            {
              "schema_version": 1,
              "id": "deeplx-custom",
              "name": "DeepLX",
              "version": "1.0.0",
              "author": "PinClip",
              "description": "自建或第三方 DeepLX 翻译接口",
              "config_schema": [
                { "key": "endpoint", "label": "Endpoint URL", "field_type": "text", "required": true, "default_value": "http://127.0.0.1:1188/translate" }
              ],
              "lang_map": { "auto": "auto", "zh-CN": "ZH", "en": "EN", "ja": "JA", "ko": "KO" },
              "request": {
                "method": "POST",
                "url": "{{config.endpoint}}",
                "headers": { "Content-Type": "application/json" },
                "body": "{\\"text\\":{{json:text}},\\"source_lang\\":{{json:source}},\\"target_lang\\":{{json:target}}}"
              },
              "response": { "text_path": "data" }
            }
            """
        )
    ]
}
