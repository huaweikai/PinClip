export interface PluginStarterTemplate {
  key: string;
  label: string;
  json: string;
}

export const PLUGIN_STARTER_TEMPLATES: PluginStarterTemplate[] = [
  {
    key: "openai",
    label: "OpenAI / DeepSeek",
    json: JSON.stringify(
      {
        schema_version: 1,
        id: "openai-compat",
        name: "OpenAI / DeepSeek 翻译",
        version: "1.0.0",
        author: "User",
        description: "兼容 OpenAI Chat Completions 的大模型翻译适配器",
        config_schema: [
          {
            key: "base_url",
            label: "API Endpoint",
            field_type: "text",
            required: true,
            default_value: "https://api.openai.com/v1/chat/completions",
            placeholder: "https://api.deepseek.com/v1/chat/completions",
            description: "任何兼容 OpenAI Chat Completions 的接口地址",
          },
          {
            key: "api_key",
            label: "API Key",
            field_type: "secret",
            required: true,
            placeholder: "sk-...",
            description: "密钥将加密权限存储在本地，不会明文暴露在主界面",
          },
          {
            key: "model",
            label: "Model",
            field_type: "select",
            required: true,
            default_value: "gpt-4o-mini",
            options: [
              { label: "gpt-4o-mini", value: "gpt-4o-mini" },
              { label: "deepseek-chat", value: "deepseek-chat" },
              { label: "qwen-plus", value: "qwen-plus" },
            ],
          },
          {
            key: "system_prompt",
            label: "System Prompt",
            field_type: "textarea",
            required: false,
            default_value:
              "You are a professional translator. Translate the user text accurately into {{target}}. Output ONLY the translated text.",
          },
        ],
        lang_map: {
          "zh-CN": "Simplified Chinese",
          en: "English",
          ja: "Japanese",
          ko: "Korean",
        },
        request: {
          method: "POST",
          url: "{{config.base_url}}",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer {{config.api_key}}",
          },
          body: '{"model":{{json:config.model}},"temperature":0.2,"messages":[{"role":"system","content":{{json:config.system_prompt}}},{"role":"user","content":{{json:text}}}]}',
        },
        response: {
          text_path: "choices.0.message.content",
        },
      },
      null,
      2
    ),
  },
  {
    key: "ollama",
    label: "Ollama 本地模型",
    json: JSON.stringify(
      {
        schema_version: 1,
        id: "ollama-local",
        name: "Ollama 本地翻译",
        version: "1.0.0",
        author: "User",
        description: "调用本机 Ollama 模型离线翻译",
        config_schema: [
          {
            key: "endpoint",
            label: "Ollama Endpoint",
            field_type: "text",
            required: true,
            default_value: "http://127.0.0.1:11434/api/chat",
          },
          {
            key: "model",
            label: "Model Name",
            field_type: "text",
            required: true,
            default_value: "qwen2.5:7b",
          },
        ],
        lang_map: {
          "zh-CN": "Simplified Chinese",
          en: "English",
          ja: "Japanese",
          ko: "Korean",
        },
        request: {
          method: "POST",
          url: "{{config.endpoint}}",
          headers: {
            "Content-Type": "application/json",
          },
          body: '{"model":{{json:config.model}},"stream":false,"messages":[{"role":"system","content":"Translate into {{target}}. Output only the translation."},{"role":"user","content":{{json:text}}}]}',
        },
        response: {
          text_path: "message.content",
        },
      },
      null,
      2
    ),
  },
  {
    key: "deeplx",
    label: "DeepLX",
    json: JSON.stringify(
      {
        schema_version: 1,
        id: "deeplx-custom",
        name: "DeepLX",
        version: "1.0.0",
        author: "User",
        description: "连接自建或第三方 DeepLX 接口",
        config_schema: [
          {
            key: "endpoint",
            label: "DeepLX URL",
            field_type: "text",
            required: true,
            default_value: "http://127.0.0.1:1188/translate",
          },
          {
            key: "token",
            label: "Access Token (Optional)",
            field_type: "secret",
            required: false,
            placeholder: "可选 Bearer Token",
          },
        ],
        lang_map: {
          auto: "auto",
          "zh-CN": "ZH",
          en: "EN",
          ja: "JA",
          ko: "KO",
        },
        request: {
          method: "POST",
          url: "{{config.endpoint}}",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer {{config.token}}",
          },
          body: '{"text":{{json:text}},"source_lang":{{json:source}},"target_lang":{{json:target}}}',
        },
        response: {
          text_path: "data",
          detected_lang_path: "source_lang",
        },
      },
      null,
      2
    ),
  },
  {
    key: "blank",
    label: "Custom HTTP",
    json: JSON.stringify(
      {
        schema_version: 1,
        id: "my-translator",
        name: "My Custom Translator",
        version: "1.0.0",
        author: "User",
        description: "Custom HTTP/JSON translation adapter",
        config_schema: [
          {
            key: "endpoint",
            label: "API URL",
            field_type: "text",
            required: true,
            default_value: "https://api.example.com/translate",
          },
          {
            key: "api_key",
            label: "API Key",
            field_type: "secret",
            required: false,
          },
        ],
        request: {
          method: "POST",
          url: "{{config.endpoint}}",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer {{config.api_key}}",
          },
          body: '{"text":{{json:text}},"from":{{json:source}},"to":{{json:target}}}',
        },
        response: {
          text_path: "result",
        },
      },
      null,
      2
    ),
  },
];
