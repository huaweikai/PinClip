using System.Text.Json.Serialization;

namespace PinClip.Windows.Core;

public sealed class ClipboardSettings
{
    [JsonPropertyName("ignore_concealed")]
    public bool IgnoreConcealed { get; set; } = true;

    [JsonPropertyName("ignore_secrets")]
    public bool IgnoreSecrets { get; set; }

    [JsonPropertyName("ignored_apps")]
    public List<string> IgnoredApps { get; set; } = [];

    [JsonPropertyName("index_image_ocr")]
    public bool IndexImageOcr { get; set; }

    [JsonPropertyName("max_items")]
    public uint MaxItems { get; set; } = 500;

    [JsonPropertyName("retention_days")]
    public uint RetentionDays { get; set; } = 30;
}

public sealed class KnownAppItem
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;
}

public sealed class AppSettingsSnapshot
{
    [JsonPropertyName("language")]
    public string Language { get; set; } = "auto";

    [JsonPropertyName("theme")]
    public string Theme { get; set; } = "auto";

    [JsonPropertyName("motion_level")]
    public string MotionLevel { get; set; } = "full";

    [JsonPropertyName("pin_focus_glow")]
    public bool PinFocusGlow { get; set; } = true;

    [JsonPropertyName("privacy_redact_avatars")]
    public bool PrivacyRedactAvatars { get; set; } = true;

    [JsonPropertyName("clipboard")]
    public ClipboardSettings Clipboard { get; set; } = new();

    [JsonPropertyName("resolved_locale")]
    public string ResolvedLocale { get; set; } = "zh-CN";
}

public sealed class LanguageUpdateResult
{
    [JsonPropertyName("language")]
    public string Language { get; set; } = "auto";

    [JsonPropertyName("resolved_locale")]
    public string ResolvedLocale { get; set; } = "zh-CN";
}

public sealed class ShortcutConfig
{
    [JsonPropertyName("clipboard")]
    public string Clipboard { get; set; } = "Alt+V";

    [JsonPropertyName("screenshot")]
    public string Screenshot { get; set; } = "Alt+A";

    [JsonPropertyName("translate")]
    public string Translate { get; set; } = "Alt+T";

    [JsonPropertyName("pin_clipboard")]
    public string PinClipboard { get; set; } = "Alt+P";
}

public sealed class ClipQuery
{
    [JsonPropertyName("query")]
    public string? Query { get; set; }

    [JsonPropertyName("filter")]
    public string? Filter { get; set; }

    [JsonPropertyName("limit")]
    public uint? Limit { get; set; }

    [JsonPropertyName("include_thumbnail_data_url")]
    public bool IncludeThumbnailDataUrl { get; set; } = false;

    [JsonPropertyName("summary_only")]
    public bool SummaryOnly { get; set; } = false;
}

public sealed class ClipItem
{
    [JsonPropertyName("id")]
    public long Id { get; set; }

    [JsonPropertyName("kind")]
    public string Kind { get; set; } = "text";

    [JsonPropertyName("content")]
    public string Content { get; set; } = string.Empty;

    [JsonPropertyName("image_path")]
    public string? ImagePath { get; set; }

    [JsonPropertyName("thumbnail_path")]
    public string? ThumbnailPath { get; set; }

    [JsonPropertyName("image_width")]
    public uint? ImageWidth { get; set; }

    [JsonPropertyName("image_height")]
    public uint? ImageHeight { get; set; }

    [JsonPropertyName("pinned")]
    public bool Pinned { get; set; }

    [JsonPropertyName("created_at")]
    public long CreatedAt { get; set; }

    [JsonPropertyName("updated_at")]
    public long UpdatedAt { get; set; }

    [JsonPropertyName("visual_kind")]
    public string? VisualKind { get; set; }

    [JsonPropertyName("preview_text")]
    public string? PreviewText { get; set; }

    [JsonPropertyName("char_count")]
    public uint CharCount { get; set; }

    // Rust serializes `[u8; 4]` as a JSON number array `[r, g, b, a]`;
    // System.Text.Json treats `byte[]` as Base64 string, so deserialize as `int[]`.
    [JsonPropertyName("color_rgba")]
    public int[]? ColorRgba { get; set; }

    [JsonPropertyName("url_host")]
    public string? UrlHost { get; set; }

    [JsonPropertyName("source_app")]
    public string? SourceApp { get; set; }

    [JsonPropertyName("source_app_name")]
    public string? SourceAppName { get; set; }

    [JsonPropertyName("content_truncated")]
    public bool ContentTruncated { get; set; }

    [JsonPropertyName("ocr_text")]
    public string? OcrText { get; set; }

    [JsonPropertyName("note")]
    public string? Note { get; set; }

    [JsonPropertyName("tags")]
    public List<string>? Tags { get; set; }

    [JsonPropertyName("has_placeholders")]
    public bool HasPlaceholders { get; set; }

    [JsonPropertyName("file_paths")]
    public List<string>? FilePaths { get; set; }

    [JsonIgnore]
    public bool IsImage => string.Equals(Kind, "image", StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public bool IsFile => string.Equals(Kind, "file", StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public string DisplayPreview => IsImage
        ? (!string.IsNullOrWhiteSpace(OcrText) ? OcrText : $"{Content}")
        : IsFile
            ? (!string.IsNullOrWhiteSpace(PreviewText) ? PreviewText : Content)
            : Content.Replace("\r\n", " ").Replace('\n', ' ').Trim();
}

public sealed class PasteResult
{
    [JsonPropertyName("pasted")]
    public bool Pasted { get; set; }

    [JsonPropertyName("needs_permission")]
    public bool NeedsPermission { get; set; }
}

public sealed class PasteStackEntry
{
    [JsonPropertyName("item_id")]
    public long ItemId { get; set; }

    [JsonPropertyName("kind")]
    public string Kind { get; set; } = "text";

    [JsonPropertyName("preview")]
    public string Preview { get; set; } = string.Empty;

    [JsonPropertyName("image_width")]
    public uint? ImageWidth { get; set; }

    [JsonPropertyName("image_height")]
    public uint? ImageHeight { get; set; }
}

public sealed class PasteStackSnapshot
{
    [JsonPropertyName("active")]
    public bool Active { get; set; }

    [JsonPropertyName("recording")]
    public bool Recording { get; set; }

    [JsonPropertyName("order")]
    public string Order { get; set; } = "fifo";

    [JsonPropertyName("count")]
    public int Count { get; set; }

    [JsonPropertyName("next_item")]
    public PasteStackEntry? NextItem { get; set; }

    [JsonPropertyName("items")]
    public List<PasteStackEntry> Items { get; set; } = [];
}

public sealed class PasteStackPasteResult
{
    [JsonPropertyName("popped")]
    public bool Popped { get; set; }

    [JsonPropertyName("pasted")]
    public bool Pasted { get; set; }

    [JsonPropertyName("needs_permission")]
    public bool NeedsPermission { get; set; }

    [JsonPropertyName("snapshot")]
    public PasteStackSnapshot Snapshot { get; set; } = new();
}

public sealed class PluginDebugLogEntry
{
    [JsonPropertyName("id")]
    public ulong Id { get; set; }

    [JsonPropertyName("timestamp_ms")]
    public long TimestampMs { get; set; }

    [JsonPropertyName("plugin_id")]
    public string PluginId { get; set; } = string.Empty;

    [JsonPropertyName("plugin_name")]
    public string PluginName { get; set; } = string.Empty;

    [JsonPropertyName("stage")]
    public string Stage { get; set; } = string.Empty;

    [JsonPropertyName("method")]
    public string Method { get; set; } = string.Empty;

    [JsonPropertyName("url")]
    public string Url { get; set; } = string.Empty;

    [JsonPropertyName("headers")]
    public Dictionary<string, string> Headers { get; set; } = [];

    [JsonPropertyName("request_body")]
    public string? RequestBody { get; set; }

    [JsonPropertyName("status")]
    public ushort? Status { get; set; }

    [JsonPropertyName("duration_ms")]
    public ulong DurationMs { get; set; }

    [JsonPropertyName("response_body")]
    public string? ResponseBody { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }
}

public sealed class PluginDebugLogState
{
    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; }

    [JsonPropertyName("logs")]
    public List<PluginDebugLogEntry> Logs { get; set; } = [];
}

public sealed class PluginSelectOption
{
    [JsonPropertyName("label")]
    public string Label { get; set; } = string.Empty;

    [JsonPropertyName("value")]
    public string Value { get; set; } = string.Empty;
}

public sealed class PluginFieldSpec
{
    [JsonPropertyName("key")]
    public string Key { get; set; } = string.Empty;

    [JsonPropertyName("label")]
    public string Label { get; set; } = string.Empty;

    [JsonPropertyName("field_type")]
    public string FieldType { get; set; } = "text";

    [JsonPropertyName("required")]
    public bool Required { get; set; }

    [JsonPropertyName("default_value")]
    public string? DefaultValue { get; set; }

    [JsonPropertyName("placeholder")]
    public string? Placeholder { get; set; }

    [JsonPropertyName("description")]
    public string? Description { get; set; }

    [JsonPropertyName("options")]
    public List<PluginSelectOption> Options { get; set; } = [];
}

public sealed class TranslatorPluginView
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("version")]
    public string Version { get; set; } = string.Empty;

    [JsonPropertyName("author")]
    public string Author { get; set; } = string.Empty;

    [JsonPropertyName("description")]
    public string Description { get; set; } = string.Empty;

    [JsonPropertyName("builtin")]
    public bool Builtin { get; set; }

    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; }

    [JsonPropertyName("configured")]
    public bool Configured { get; set; }

    [JsonPropertyName("is_default")]
    public bool IsDefault { get; set; }

    [JsonPropertyName("priority")]
    public int Priority { get; set; }

    [JsonPropertyName("config_schema")]
    public List<PluginFieldSpec> ConfigSchema { get; set; } = [];

    [JsonPropertyName("config")]
    public Dictionary<string, string> Config { get; set; } = new();

    [JsonPropertyName("custom_spec_json")]
    public string? CustomSpecJson { get; set; }

    [JsonPropertyName("is_llm")]
    public bool IsLlm { get; set; }
}

public sealed class GlossaryEntry
{
    [JsonPropertyName("source")]
    public string Source { get; set; } = string.Empty;

    [JsonPropertyName("target")]
    public string Target { get; set; } = string.Empty;
}

public sealed class TranslateRequest
{
    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("source_lang")]
    public string? SourceLang { get; set; }

    [JsonPropertyName("target_lang")]
    public string? TargetLang { get; set; }

    [JsonPropertyName("provider_id")]
    public string? ProviderId { get; set; }

    [JsonPropertyName("scene")]
    public string Scene { get; set; } = "standard";
}

public sealed class MultiTranslateRequest
{
    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("source_lang")]
    public string? SourceLang { get; set; }

    [JsonPropertyName("target_lang")]
    public string? TargetLang { get; set; }

    [JsonPropertyName("scene")]
    public string Scene { get; set; } = "standard";

    [JsonPropertyName("provider_ids")]
    public List<string>? ProviderIds { get; set; }
}

public sealed class MultiTranslateItem
{
    [JsonPropertyName("provider_id")]
    public string ProviderId { get; set; } = string.Empty;

    [JsonPropertyName("provider_name")]
    public string ProviderName { get; set; } = string.Empty;

    [JsonPropertyName("translated_text")]
    public string? TranslatedText { get; set; }

    [JsonPropertyName("detected_source_lang")]
    public string? DetectedSourceLang { get; set; }

    [JsonPropertyName("resolved_target_lang")]
    public string ResolvedTargetLang { get; set; } = string.Empty;

    [JsonPropertyName("duration_ms")]
    public ulong DurationMs { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }
}

public sealed class MultiTranslateResponse
{
    [JsonPropertyName("results")]
    public List<MultiTranslateItem> Results { get; set; } = [];

    [JsonPropertyName("detected_source_lang")]
    public string? DetectedSourceLang { get; set; }

    [JsonPropertyName("resolved_target_lang")]
    public string ResolvedTargetLang { get; set; } = string.Empty;
}

public sealed class TranslateStreamStartResult
{
    [JsonPropertyName("job_id")]
    public ulong JobId { get; set; }
}

public sealed class TranslateStreamSnapshot
{
    [JsonPropertyName("job_id")]
    public ulong JobId { get; set; }

    [JsonPropertyName("status")]
    public string Status { get; set; } = string.Empty;

    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("provider_id")]
    public string? ProviderId { get; set; }

    [JsonPropertyName("detected_source_lang")]
    public string? DetectedSourceLang { get; set; }

    [JsonPropertyName("resolved_target_lang")]
    public string? ResolvedTargetLang { get; set; }

    [JsonPropertyName("fallback_from")]
    public string? FallbackFrom { get; set; }

    [JsonPropertyName("dictionary")]
    public DictionaryEntry? Dictionary { get; set; }

    [JsonPropertyName("history_id")]
    public long? HistoryId { get; set; }

    [JsonPropertyName("history_starred")]
    public bool HistoryStarred { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }
}

public sealed class DictionaryPosGroup
{
    [JsonPropertyName("pos")]
    public string Pos { get; set; } = string.Empty;

    [JsonPropertyName("terms")]
    public List<string> Terms { get; set; } = [];
}

public sealed class DictionaryEntry
{
    [JsonPropertyName("phonetic")]
    public string? Phonetic { get; set; }

    [JsonPropertyName("target_phonetic")]
    public string? TargetPhonetic { get; set; }

    [JsonPropertyName("groups")]
    public List<DictionaryPosGroup> Groups { get; set; } = [];

    [JsonIgnore]
    public bool IsEmpty =>
        string.IsNullOrWhiteSpace(Phonetic)
        && string.IsNullOrWhiteSpace(TargetPhonetic)
        && Groups.Count == 0;
}

public sealed class TranslateResponse
{
    [JsonPropertyName("provider_id")]
    public string ProviderId { get; set; } = string.Empty;

    [JsonPropertyName("translated_text")]
    public string TranslatedText { get; set; } = string.Empty;

    [JsonPropertyName("detected_source_lang")]
    public string? DetectedSourceLang { get; set; }

    [JsonPropertyName("resolved_target_lang")]
    public string ResolvedTargetLang { get; set; } = string.Empty;

    [JsonPropertyName("fallback_from")]
    public string? FallbackFrom { get; set; }

    [JsonPropertyName("dictionary")]
    public DictionaryEntry? Dictionary { get; set; }

    [JsonPropertyName("history_id")]
    public long? HistoryId { get; set; }

    [JsonPropertyName("history_starred")]
    public bool HistoryStarred { get; set; }
}

public sealed class TranslateHistoryItem
{
    [JsonPropertyName("id")]
    public long Id { get; set; }

    [JsonPropertyName("source_text")]
    public string SourceText { get; set; } = string.Empty;

    [JsonPropertyName("translated_text")]
    public string TranslatedText { get; set; } = string.Empty;

    [JsonPropertyName("source_lang")]
    public string? SourceLang { get; set; }

    [JsonPropertyName("target_lang")]
    public string TargetLang { get; set; } = string.Empty;

    [JsonPropertyName("provider_id")]
    public string ProviderId { get; set; } = string.Empty;

    [JsonPropertyName("created_at")]
    public long CreatedAt { get; set; }

    [JsonPropertyName("starred")]
    public bool Starred { get; set; }
}

public sealed class OcrTableResult
{
    [JsonPropertyName("rows")]
    public int Rows { get; set; }

    [JsonPropertyName("cols")]
    public int Cols { get; set; }

    [JsonPropertyName("tsv")]
    public string Tsv { get; set; } = string.Empty;

    [JsonPropertyName("markdown")]
    public string Markdown { get; set; } = string.Empty;
}

public sealed class OcrBlock
{
    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("x")]
    public double X { get; set; }

    [JsonPropertyName("y")]
    public double Y { get; set; }

    [JsonPropertyName("width")]
    public double Width { get; set; }

    [JsonPropertyName("height")]
    public double Height { get; set; }

    [JsonPropertyName("bg_color")]
    public string BgColor { get; set; } = "transparent";

    [JsonPropertyName("text_color")]
    public string TextColor { get; set; } = "#f8fafc";
}

public sealed class PrivacyRegion
{
    [JsonPropertyName("x")]
    public double X { get; set; }

    [JsonPropertyName("y")]
    public double Y { get; set; }

    [JsonPropertyName("width")]
    public double Width { get; set; }

    [JsonPropertyName("height")]
    public double Height { get; set; }

    [JsonPropertyName("kind")]
    public string Kind { get; set; } = string.Empty;
}

[JsonConverter(typeof(JsonStringEnumConverter<PrivacyDetectorStatus>))]
public enum PrivacyDetectorStatus
{
    Skipped,
    Completed,
    Unavailable,
    Failed,
}

public sealed class PrivacyScanResult
{
    [JsonPropertyName("needs_pixels")]
    public bool NeedsPixels { get; set; }

    [JsonPropertyName("regions")]
    public List<PrivacyRegion> Regions { get; set; } = [];

    [JsonPropertyName("ocr")]
    public PrivacyDetectorStatus Ocr { get; set; }

    [JsonPropertyName("ner")]
    public PrivacyDetectorStatus Ner { get; set; }

    [JsonPropertyName("chat")]
    public PrivacyDetectorStatus Chat { get; set; }

    [JsonPropertyName("faces")]
    public PrivacyDetectorStatus Faces { get; set; }

    [JsonIgnore]
    public bool HasFailure => Ocr == PrivacyDetectorStatus.Failed || Ner == PrivacyDetectorStatus.Failed
        || Chat == PrivacyDetectorStatus.Failed || Faces == PrivacyDetectorStatus.Failed;
}

public sealed class PackStatus
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("installed")]
    public bool Installed { get; set; }

    [JsonPropertyName("version")]
    public string? Version { get; set; }

    [JsonPropertyName("source")]
    public string? Source { get; set; }

    [JsonPropertyName("pack_dir")]
    public string? PackDir { get; set; }

    [JsonPropertyName("can_remove")]
    public bool CanRemove { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }
}

public sealed class PackInstallResult
{
    [JsonPropertyName("installed")]
    public PackStatus Installed { get; set; } = new();

    [JsonPropertyName("packs")]
    public List<PackStatus> Packs { get; set; } = [];
}

public sealed class TranslatedBlock
{
    [JsonPropertyName("original")]
    public string Original { get; set; } = string.Empty;

    [JsonPropertyName("translated")]
    public string Translated { get; set; } = string.Empty;

    [JsonPropertyName("x")]
    public double X { get; set; }

    [JsonPropertyName("y")]
    public double Y { get; set; }

    [JsonPropertyName("width")]
    public double Width { get; set; }

    [JsonPropertyName("height")]
    public double Height { get; set; }

    [JsonPropertyName("bg_color")]
    public string BgColor { get; set; } = "rgba(24, 24, 27, 0.92)";

    [JsonPropertyName("text_color")]
    public string TextColor { get; set; } = "#f8fafc";
}

public sealed class ImageTranslateFileResult
{
    [JsonPropertyName("png_path")]
    public string PngPath { get; set; } = string.Empty;

    [JsonPropertyName("image_width")]
    public uint ImageWidth { get; set; }

    [JsonPropertyName("image_height")]
    public uint ImageHeight { get; set; }

    [JsonPropertyName("provider_id")]
    public string ProviderId { get; set; } = string.Empty;

    [JsonPropertyName("detected_source_lang")]
    public string? DetectedSourceLang { get; set; }

    [JsonPropertyName("resolved_target_lang")]
    public string ResolvedTargetLang { get; set; } = string.Empty;

    [JsonPropertyName("fallback_from")]
    public string? FallbackFrom { get; set; }

    [JsonPropertyName("blocks")]
    public List<TranslatedBlock> Blocks { get; set; } = [];
}

public sealed class RetranslateBlocksResult
{
    [JsonPropertyName("blocks")]
    public List<TranslatedBlock> Blocks { get; set; } = [];

    [JsonPropertyName("provider_id")]
    public string ProviderId { get; set; } = string.Empty;

    [JsonPropertyName("detected_source_lang")]
    public string? DetectedSourceLang { get; set; }

    [JsonPropertyName("resolved_target_lang")]
    public string ResolvedTargetLang { get; set; } = string.Empty;

    [JsonPropertyName("fallback_from")]
    public string? FallbackFrom { get; set; }
}

public sealed class CapturedMonitorInfo
{
    [JsonPropertyName("x")]
    public int X { get; set; }

    [JsonPropertyName("y")]
    public int Y { get; set; }

    [JsonPropertyName("width")]
    public uint Width { get; set; }

    [JsonPropertyName("height")]
    public uint Height { get; set; }

    [JsonPropertyName("scale_factor")]
    public float ScaleFactor { get; set; } = 1.0f;

    [JsonPropertyName("image_width")]
    public uint ImageWidth { get; set; }

    [JsonPropertyName("image_height")]
    public uint ImageHeight { get; set; }

    [JsonPropertyName("png_path")]
    public string PngPath { get; set; } = string.Empty;
}

public sealed class CropResult
{
    [JsonPropertyName("png_path")]
    public string PngPath { get; set; } = string.Empty;

    [JsonPropertyName("width")]
    public uint Width { get; set; }

    [JsonPropertyName("height")]
    public uint Height { get; set; }
}

public sealed class BackupConfig
{
    [JsonPropertyName("provider")]
    public string Provider { get; set; } = "webdav";

    [JsonPropertyName("url")]
    public string Url { get; set; } = string.Empty;

    [JsonPropertyName("username")]
    public string Username { get; set; } = string.Empty;

    [JsonPropertyName("password")]
    public string Password { get; set; } = string.Empty;

    [JsonPropertyName("remote_dir")]
    public string RemoteDir { get; set; } = "PinClip";

    [JsonPropertyName("include_images")]
    public bool IncludeImages { get; set; }

    [JsonPropertyName("save_passphrase")]
    public bool SavePassphrase { get; set; }

    [JsonPropertyName("auto_enabled")]
    public bool AutoEnabled { get; set; }

    [JsonPropertyName("auto_interval_minutes")]
    public uint AutoIntervalMinutes { get; set; } = 1440;

    [JsonPropertyName("version_count")]
    public uint VersionCount { get; set; } = 5;
}

public sealed class BackupStateSnapshot
{
    [JsonPropertyName("last_success_at_ms")]
    public long? LastSuccessAtMs { get; set; }

    [JsonPropertyName("last_attempt_at_ms")]
    public long? LastAttemptAtMs { get; set; }

    [JsonPropertyName("last_fingerprint")]
    public string? LastFingerprint { get; set; }

    [JsonPropertyName("last_error")]
    public string? LastError { get; set; }

    [JsonPropertyName("last_error_at_ms")]
    public long? LastErrorAtMs { get; set; }

    [JsonPropertyName("has_saved_passphrase")]
    public bool HasSavedPassphrase { get; set; }
}

public sealed class BackupVersion
{
    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("created_at_ms")]
    public long? CreatedAtMs { get; set; }

    [JsonPropertyName("size")]
    public ulong? Size { get; set; }

    [JsonPropertyName("latest")]
    public bool Latest { get; set; }
}

public sealed class AutoBackupOutcome
{
    [JsonPropertyName("ran")]
    public bool Ran { get; set; }

    [JsonPropertyName("status")]
    public string Status { get; set; } = string.Empty;

    [JsonPropertyName("reason")]
    public string? Reason { get; set; }

    [JsonPropertyName("result")]
    public BackupRunResult? Result { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }
}

public sealed class BackupRunResult
{
    [JsonPropertyName("bytes")]
    public ulong Bytes { get; set; }

    [JsonPropertyName("encrypted")]
    public bool Encrypted { get; set; }

    [JsonPropertyName("include_images")]
    public bool IncludeImages { get; set; }

    [JsonPropertyName("image_count")]
    public int ImageCount { get; set; }
}

public sealed class BackupRestoreResult
{
    [JsonPropertyName("restored_settings")]
    public bool RestoredSettings { get; set; }

    [JsonPropertyName("restored_shortcuts")]
    public bool RestoredShortcuts { get; set; }

    [JsonPropertyName("restored_plugins")]
    public bool RestoredPlugins { get; set; }

    [JsonPropertyName("restored_clipboard")]
    public bool RestoredClipboard { get; set; }

    [JsonPropertyName("restored_images")]
    public int RestoredImages { get; set; }

    [JsonPropertyName("safety_path")]
    public string? SafetyPath { get; set; }
}

public sealed class DevInsight
{
    [JsonPropertyName("kind")]
    public string Kind { get; set; } = string.Empty;

    [JsonPropertyName("status")]
    public string? Status { get; set; }

    [JsonPropertyName("label_key")]
    public string LabelKey { get; set; } = string.Empty;

    [JsonPropertyName("value")]
    public string Value { get; set; } = string.Empty;
}

public sealed class DevTransform
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("output")]
    public string Output { get; set; } = string.Empty;
}

public sealed class DevInspectResult
{
    [JsonPropertyName("insights")]
    public List<DevInsight> Insights { get; set; } = [];

    [JsonPropertyName("transforms")]
    public List<DevTransform> Transforms { get; set; } = [];
}

public sealed class IdentifierVariant
{
    [JsonPropertyName("style")]
    public string Style { get; set; } = string.Empty;

    [JsonPropertyName("value")]
    public string Value { get; set; } = string.Empty;
}

public sealed class DiffSpan
{
    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("changed")]
    public bool Changed { get; set; }
}

public sealed class DiffLine
{
    [JsonPropertyName("kind")]
    public string Kind { get; set; } = "equal";

    [JsonPropertyName("left_line")]
    public int? LeftLine { get; set; }

    [JsonPropertyName("right_line")]
    public int? RightLine { get; set; }

    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("spans")]
    public List<DiffSpan> Spans { get; set; } = [];
}

public sealed class TextDiffResult
{
    [JsonPropertyName("identical")]
    public bool Identical { get; set; }

    [JsonPropertyName("can_semantic_json")]
    public bool CanSemanticJson { get; set; }

    [JsonPropertyName("semantic_json_applied")]
    public bool SemanticJsonApplied { get; set; }

    [JsonPropertyName("added_lines")]
    public int AddedLines { get; set; }

    [JsonPropertyName("removed_lines")]
    public int RemovedLines { get; set; }

    [JsonPropertyName("unchanged_lines")]
    public int UnchangedLines { get; set; }

    [JsonPropertyName("lines")]
    public List<DiffLine> Lines { get; set; } = [];

    [JsonPropertyName("truncated")]
    public bool Truncated { get; set; }
}

public sealed class GeneratedQrPng
{
    [JsonPropertyName("png_path")]
    public string PngPath { get; set; } = string.Empty;

    [JsonPropertyName("width")]
    public uint Width { get; set; }

    [JsonPropertyName("height")]
    public uint Height { get; set; }
}

public sealed class RecorderStatus
{
    [JsonPropertyName("available")]
    public bool Available { get; set; }

    [JsonPropertyName("recording")]
    public bool Recording { get; set; }

    [JsonPropertyName("elapsed_ms")]
    public ulong ElapsedMs { get; set; }

    [JsonPropertyName("frames")]
    public ulong Frames { get; set; }

    [JsonPropertyName("format")]
    public string? Format { get; set; }

    [JsonPropertyName("output_path")]
    public string? OutputPath { get; set; }
}

public sealed class RecorderFinishResult
{
    [JsonPropertyName("path")]
    public string Path { get; set; } = string.Empty;

    [JsonPropertyName("duration_ms")]
    public ulong DurationMs { get; set; }

    [JsonPropertyName("frames")]
    public ulong Frames { get; set; }

    [JsonPropertyName("bytes")]
    public ulong Bytes { get; set; }

    [JsonPropertyName("format")]
    public string Format { get; set; } = "mp4";
}

public sealed class ScrollStartResult
{
    [JsonPropertyName("session_id")]
    public ulong SessionId { get; set; }

    [JsonPropertyName("max_height")]
    public uint MaxHeight { get; set; }
}

public sealed class ScrollTickResult
{
    [JsonPropertyName("status")]
    public string Status { get; set; } = "unchanged";

    [JsonPropertyName("session_id")]
    public ulong SessionId { get; set; }

    [JsonPropertyName("width")]
    public uint Width { get; set; }

    [JsonPropertyName("height")]
    public uint Height { get; set; }

    [JsonPropertyName("added_rows")]
    public uint AddedRows { get; set; }

    [JsonPropertyName("frames")]
    public uint Frames { get; set; }

    [JsonPropertyName("preview_png_b64")]
    public string? PreviewPngB64 { get; set; }
}

public sealed class ScrollFinishResult
{
    [JsonPropertyName("png_path")]
    public string PngPath { get; set; } = string.Empty;

    [JsonPropertyName("width")]
    public uint Width { get; set; }

    [JsonPropertyName("height")]
    public uint Height { get; set; }

    [JsonPropertyName("frames")]
    public uint Frames { get; set; }
}
