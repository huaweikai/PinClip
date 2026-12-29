using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PinClip.Windows.Core;

public sealed class PinClipClient : IDisposable
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private IntPtr _handle;
    private readonly PinClipNative.EventCallbackDelegate _callbackDelegate;
    private readonly ReaderWriterLockSlim _handleLock = new(LockRecursionPolicy.NoRecursion);
    private bool _disposed;

    public event Action? ClipboardChanged;
    public event Action? PasteStackChanged;
    public event Action? PluginsChanged;
    public event Action? HistoryChanged;
    public event Action? PluginDebugLogChanged;
    public event Action? TranslateStreamUpdated;
    public event Action? LanguageChanged;
    public event Action? ThemeChanged;
    public event Action? MotionChanged;
    public event Action? PinGlowChanged;
    public event Action? ShortcutsChanged;

    private sealed class FfiEnvelope<T>
    {
        [JsonPropertyName("ok")]
        public bool Ok { get; set; }

        [JsonPropertyName("data")]
        public T? Data { get; set; }

        [JsonPropertyName("error")]
        public string? Error { get; set; }
    }

    public PinClipClient(string? dataDir = null)
    {
        _handle = PinClipNative.pinclip_create(dataDir, out var errPtr);
        if (_handle == IntPtr.Zero)
        {
            var err = PinClipNative.ReadAndFreeUtf8(errPtr);
            throw new InvalidOperationException(string.IsNullOrWhiteSpace(err)
                ? "Failed to initialize PinClip Rust core."
                : err);
        }

        _callbackDelegate = OnCoreEvent;
        PinClipNative.pinclip_set_event_callback(_handle, _callbackDelegate, IntPtr.Zero);
    }

    public void StartClipboardWatcher()
    {
        _handleLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            PinClipNative.pinclip_start_clipboard_watcher(_handle);
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void StopClipboardWatcher()
    {
        _handleLock.EnterReadLock();
        try
        {
            if (_disposed || _handle == IntPtr.Zero) return;
            PinClipNative.pinclip_stop_clipboard_watcher(_handle);
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    private void OnCoreEvent(IntPtr eventNameUtf8, IntPtr _)
    {
        if (_disposed || eventNameUtf8 == IntPtr.Zero) return;
        var name = Marshal.PtrToStringUTF8(eventNameUtf8);
        if (string.IsNullOrEmpty(name)) return;

        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        void DispatchEvent()
        {
            if (_disposed) return;
            switch (name)
            {
                case "clipboard:changed":
                    ClipboardChanged?.Invoke();
                    break;
                case "clipboard:stack-changed":
                    PasteStackChanged?.Invoke();
                    break;
                case "translate:plugins-changed":
                    PluginsChanged?.Invoke();
                    break;
                case "translate:history-changed":
                    HistoryChanged?.Invoke();
                    break;
                case "translate:debug-log-changed":
                    PluginDebugLogChanged?.Invoke();
                    break;
                case "translate:stream-updated":
                    TranslateStreamUpdated?.Invoke();
                    break;
                case "app:language-changed":
                    LanguageChanged?.Invoke();
                    break;
                case "app:theme-changed":
                    ThemeChanged?.Invoke();
                    break;
                case "app:motion-changed":
                    MotionChanged?.Invoke();
                    break;
                case "app:pin-glow-changed":
                    PinGlowChanged?.Invoke();
                    break;
                case "shortcuts:changed":
                    ShortcutsChanged?.Invoke();
                    break;
            }
        }

        // A native callback can run inside Invoke while the handle read lock is held.
        // Let the native call return before a WPF listener makes another core call.
        if (dispatcher is not null)
        {
            dispatcher.BeginInvoke(DispatchEvent);
        }
        else
        {
            DispatchEvent();
        }
    }

    public T Invoke<T>(string action, object? payload = null)
    {
        var jsonPayload = payload is null ? "{}" : JsonSerializer.Serialize(payload, JsonOptions);
        string raw;
        _handleLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            var ptr = PinClipNative.pinclip_invoke(_handle, action, jsonPayload);
            raw = PinClipNative.ReadAndFreeUtf8(ptr);
        }
        finally
        {
            _handleLock.ExitReadLock();
        }

        var env = JsonSerializer.Deserialize<FfiEnvelope<T>>(raw, JsonOptions)
            ?? throw new InvalidOperationException($"Invalid FFI response for action '{action}'.");
        if (!env.Ok)
        {
            throw new InvalidOperationException(env.Error ?? $"PinClip core error in '{action}'.");
        }
        return env.Data!;
    }

    public void InvokeVoid(string action, object? payload = null)
    {
        _ = Invoke<JsonElement?>(action, payload);
    }

    public Task<T> InvokeAsync<T>(string action, object? payload = null)
        => Task.Run(() => Invoke<T>(action, payload));

    public Task InvokeVoidAsync(string action, object? payload = null)
        => Task.Run(() => InvokeVoid(action, payload));

    // Convenience typed APIs
    public AppSettingsSnapshot GetAppSettings() => Invoke<AppSettingsSnapshot>("get_app_settings");
    public LanguageUpdateResult SetLanguage(string language) => Invoke<LanguageUpdateResult>("set_language", new { language });
    public string SetTheme(string theme) => Invoke<string>("set_theme", new { theme });
    public string SetMotionLevel(string motionLevel) => Invoke<string>("set_motion_level", new { motion_level = motionLevel });
    public bool SetPinFocusGlow(bool enabled) => Invoke<bool>("set_pin_focus_glow", new { enabled });
    public bool SetPrivacyRedactAvatars(bool enabled) => Invoke<bool>("set_privacy_redact_avatars", new { enabled });
    public ClipboardSettings SaveClipboardSettings(ClipboardSettings settings) => Invoke<ClipboardSettings>("save_clipboard_settings", settings);

    public ShortcutConfig GetShortcuts() => Invoke<ShortcutConfig>("get_shortcuts");
    public ShortcutConfig SaveShortcuts(ShortcutConfig config) => Invoke<ShortcutConfig>("save_shortcuts", config);
    public ShortcutConfig ResetShortcuts() => Invoke<ShortcutConfig>("reset_shortcuts");

    public BackupConfig GetBackupConfig() => Invoke<BackupConfig>("backup_get_config");
    public BackupConfig SaveBackupConfig(BackupConfig config, string? passphrase = null) => Invoke<BackupConfig>("backup_save_config", new
    {
        provider = config.Provider,
        url = config.Url,
        username = config.Username,
        password = config.Password,
        remote_dir = config.RemoteDir,
        include_images = config.IncludeImages,
        save_passphrase = config.SavePassphrase,
        auto_enabled = config.AutoEnabled,
        auto_interval_minutes = config.AutoIntervalMinutes,
        version_count = config.VersionCount,
        passphrase,
    });
    public Task<BackupRunResult> RunBackupAsync(string? passphrase) => InvokeAsync<BackupRunResult>("backup_run", new { passphrase });
    public Task<BackupRestoreResult> RestoreBackupAsync(string? passphrase, string? version = null) => InvokeAsync<BackupRestoreResult>("backup_restore", new { passphrase, version });
    public BackupStateSnapshot GetBackupState() => Invoke<BackupStateSnapshot>("backup_get_state");
    public Task<List<BackupVersion>> ListBackupVersionsAsync() => InvokeAsync<List<BackupVersion>>("backup_list_versions");
    public AutoBackupOutcome AutoBackupTick() => Invoke<AutoBackupOutcome>("backup_auto_tick");

    public List<ClipItem> ListClipboard(ClipQuery query) => Invoke<List<ClipItem>>("clipboard_list", query);
    public Task<List<ClipItem>> ListClipboardAsync(ClipQuery query) => InvokeAsync<List<ClipItem>>("clipboard_list", query);
    public List<KnownAppItem> ListKnownClipboardApps() => Invoke<List<KnownAppItem>>("clipboard_list_known_apps");
    public Task<string> GetClipboardContentAsync(long id) => InvokeAsync<string>("clipboard_get_content", new { id });
    public void CaptureFrontmostApp() => InvokeVoid("clipboard_capture_frontmost");
    public void RestorePreviousApp() => InvokeVoid("clipboard_restore_previous");
    public PasteResult CopyClipboardItem(long id, bool autoPaste = true) => Invoke<PasteResult>("clipboard_copy_item", new { id, auto_paste = autoPaste });
    public PasteResult CopyClipboardText(string text, bool autoPaste = true) => Invoke<PasteResult>("clipboard_copy_text", new { text, auto_paste = autoPaste });
    public PasteResult CopyClipboardFilePaths(long id, bool autoPaste = true) => Invoke<PasteResult>("clipboard_copy_file_paths", new { id, auto_paste = autoPaste });
    public ClipItem UpdateClipboardSnippet(long id, string? note, string? content) => Invoke<ClipItem>("clipboard_update_snippet", new { id, note, content });
    public string GetClipboardContent(long id) => Invoke<string>("clipboard_get_content", new { id });
    public bool ToggleClipboardPin(long id) => Invoke<bool>("clipboard_toggle_pin", new { id });
    public void DeleteClipboardItem(long id) => InvokeVoid("clipboard_delete", new { id });
    public void ClearUnpinnedClipboard() => InvokeVoid("clipboard_clear_unpinned");

    public PasteStackSnapshot PasteStackState() => Invoke<PasteStackSnapshot>("paste_stack_state");
    public PasteStackSnapshot PasteStackStart() => Invoke<PasteStackSnapshot>("paste_stack_start");
    public PasteStackSnapshot PasteStackStop() => Invoke<PasteStackSnapshot>("paste_stack_stop");
    public PasteStackSnapshot PasteStackSetRecording(bool recording) => Invoke<PasteStackSnapshot>("paste_stack_set_recording", new { recording });
    public PasteStackSnapshot PasteStackSetOrder(string order) => Invoke<PasteStackSnapshot>("paste_stack_set_order", new { order });
    public PasteStackSnapshot PasteStackEnqueue(long id) => Invoke<PasteStackSnapshot>("paste_stack_enqueue", new { id });
    public PasteStackSnapshot PasteStackSkip() => Invoke<PasteStackSnapshot>("paste_stack_skip");
    public PasteStackSnapshot PasteStackClear() => Invoke<PasteStackSnapshot>("paste_stack_clear");
    public PasteStackPasteResult PasteStackPasteNext(bool autoPaste = true) => Invoke<PasteStackPasteResult>("paste_stack_paste_next", new { auto_paste = autoPaste });
    public Task<string?> CaptureSelectedTextAsync() => InvokeAsync<string?>("capture_selected_text");

    public List<TranslatorPluginView> ListTranslatorPlugins() => Invoke<List<TranslatorPluginView>>("list_translator_plugins");
    public List<TranslatorPluginView> SetPluginEnabled(string id, bool enabled) => Invoke<List<TranslatorPluginView>>("translate_set_plugin_enabled", new { id, enabled });
    public List<TranslatorPluginView> SetPluginDefault(string id) => Invoke<List<TranslatorPluginView>>("translate_set_plugin_default", new { id });
    public List<TranslatorPluginView> MovePlugin(string id, string direction) => Invoke<List<TranslatorPluginView>>("translate_move_plugin", new { id, direction });
    public List<TranslatorPluginView> SavePluginConfig(string id, Dictionary<string, string> config) => Invoke<List<TranslatorPluginView>>("translate_save_plugin_config", new { id, config });
    public List<TranslatorPluginView> InstallCustomPlugin(string specJson) => Invoke<List<TranslatorPluginView>>("translate_install_custom_plugin", new { spec_json = specJson });
    public List<TranslatorPluginView> DeleteCustomPlugin(string id) => Invoke<List<TranslatorPluginView>>("translate_delete_custom_plugin", new { id });
    public List<TranslatorPluginView> ReloadPlugins() => Invoke<List<TranslatorPluginView>>("translate_reload_plugins");
    public string GetPluginsDir() => Invoke<string>("translate_get_plugins_dir");
    public PluginDebugLogState GetPluginDebugLogState() => Invoke<PluginDebugLogState>("translate_debug_log_state");
    public PluginDebugLogState SetPluginDebugLogging(bool enabled) => Invoke<PluginDebugLogState>("translate_set_debug_logging", new { enabled });
    public PluginDebugLogState ClearPluginDebugLogs() => Invoke<PluginDebugLogState>("translate_clear_debug_logs");
    public List<TranslateHistoryItem> ListTranslateHistory(uint? limit = null, string? query = null, bool starredOnly = false) =>
        Invoke<List<TranslateHistoryItem>>("translate_history_list", new
        {
            limit,
            query = string.IsNullOrWhiteSpace(query) ? null : query,
            starred_only = starredOnly
        });
    public bool ToggleTranslateHistoryStar(long id) => Invoke<bool>("translate_history_toggle_star", new { id });
    public void DeleteTranslateHistoryItem(long id) => InvokeVoid("translate_history_delete", new { id });
    public void ClearTranslateHistory(bool keepStarred = false) => InvokeVoid("translate_history_clear", new { keep_starred = keepStarred });
    public string ExportTranslateHistory(string format, bool starredOnly = false) =>
        Invoke<string>("translate_history_export", new { format, starred_only = starredOnly });

    public List<GlossaryEntry> ListGlossary() => Invoke<List<GlossaryEntry>>("translate_glossary_list");
    public List<GlossaryEntry> SaveGlossary(List<GlossaryEntry> entries) =>
        Invoke<List<GlossaryEntry>>("translate_glossary_save", new { entries });

    public T? InvokeOptional<T>(string action, object? payload = null)
    {
        var jsonPayload = payload is null ? "{}" : JsonSerializer.Serialize(payload, JsonOptions);
        string raw;
        _handleLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            var ptr = PinClipNative.pinclip_invoke(_handle, action, jsonPayload);
            raw = PinClipNative.ReadAndFreeUtf8(ptr);
        }
        finally
        {
            _handleLock.ExitReadLock();
        }

        var env = JsonSerializer.Deserialize<FfiEnvelope<T>>(raw, JsonOptions)
            ?? throw new InvalidOperationException($"Invalid FFI response for action '{action}'.");
        if (!env.Ok)
        {
            throw new InvalidOperationException(env.Error ?? $"Action '{action}' failed.");
        }
        return env.Data;
    }

    public Task<TranslateResponse> TranslateTextAsync(TranslateRequest req) => InvokeAsync<TranslateResponse>("translate_text", req);
    public Task<MultiTranslateResponse> TranslateTextMultiAsync(MultiTranslateRequest req) => InvokeAsync<MultiTranslateResponse>("translate_text_multi", req);
    public ulong StartTranslateStream(TranslateRequest req) => Invoke<TranslateStreamStartResult>("translate_stream_start", req).JobId;
    public TranslateStreamSnapshot? GetTranslateStreamState(ulong? jobId = null) =>
        InvokeOptional<TranslateStreamSnapshot>("translate_stream_state", jobId.HasValue ? new { job_id = jobId.Value } : null);
    public void CancelTranslateStream() => InvokeVoid("translate_stream_cancel");
    public Task<TranslateResponse> TestProviderAsync(string providerId) => InvokeAsync<TranslateResponse>("translate_test_provider", new { provider_id = providerId });
    public Task<RetranslateBlocksResult> RetranslateBlocksAsync(List<TranslatedBlock> blocks, string? providerId, string? targetLang)
        => InvokeAsync<RetranslateBlocksResult>("translate_retranslate_blocks", new { blocks, provider_id = providerId, target_lang = targetLang });

    public CapturedMonitorInfo CaptureMonitor(int? cursorX, int? cursorY)
        => Invoke<CapturedMonitorInfo>("capture_monitor", new { cursor_x = cursorX, cursor_y = cursorY });
    public CropResult CropImageFile(string pngPath, double x, double y, double width, double height)
        => Invoke<CropResult>("crop_image_file", new { png_path = pngPath, rect = new { x, y, width, height } });
    public Task<List<OcrBlock>> OcrImageFileAsync(string pngPath, bool detailed = false)
        => InvokeAsync<List<OcrBlock>>("ocr_image_file", new { png_path = pngPath, detailed, bundled_packs_dir = BundledPacksDir });
    public OcrTableResult OcrBlocksToTable(List<OcrBlock> blocks)
        => Invoke<OcrTableResult>("ocr_blocks_to_table", new
        {
            blocks = blocks.Select(b => new { text = b.Text, x = b.X, y = b.Y, width = b.Width, height = b.Height }).ToList()
        });
    public Task<OcrTableResult> OcrTableFromImageFileAsync(string pngPath)
        => InvokeAsync<OcrTableResult>("ocr_table_from_image_file", new { png_path = pngPath, bundled_packs_dir = BundledPacksDir });
    public Task<List<string>> DetectQrInImageFileAsync(string pngPath)
        => InvokeAsync<List<string>>("detect_qr_in_image_file", new { png_path = pngPath });
    public static string BundledPacksDir => Path.Combine(AppContext.BaseDirectory, "packs");
    public Task<List<PrivacyRegion>> DetectPrivacyRegionsAsync(
        string pngPath,
        bool? includeText = null,
        bool? includeAvatars = null)
        => InvokeAsync<List<PrivacyRegion>>("detect_privacy_regions", new
        {
            png_path = pngPath,
            bundled_packs_dir = BundledPacksDir,
            include_text = includeText,
            include_avatars = includeAvatars,
        });
    public ulong BeginPrivacySelection() => Invoke<ulong>("privacy_begin_selection");

    public void EndPrivacySelection(ulong selectionId)
        => InvokeVoid("privacy_end_selection", new { selection_id = selectionId });

    public PrivacyScanResult ScanPrivacySelection(
        ulong selectionId, bool includeText, bool includeAvatars,
        byte[]? pixels = null, uint width = 0, uint height = 0)
    {
        string raw;
        _handleLock.EnterReadLock();
        var pinned = default(GCHandle);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            if (pixels is not null) pinned = GCHandle.Alloc(pixels, GCHandleType.Pinned);
            var ptr = PinClipNative.pinclip_privacy_scan_bgra(
                _handle, selectionId, pinned.IsAllocated ? pinned.AddrOfPinnedObject() : IntPtr.Zero,
                (nuint)(pixels?.Length ?? 0), width, height, includeText, includeAvatars, BundledPacksDir);
            raw = PinClipNative.ReadAndFreeUtf8(ptr);
        }
        finally
        {
            if (pinned.IsAllocated) pinned.Free();
            _handleLock.ExitReadLock();
        }
        var envelope = JsonSerializer.Deserialize<FfiEnvelope<PrivacyScanResult>>(raw, JsonOptions);
        if (envelope is not { Ok: true, Data: { } result })
            throw new InvalidOperationException(envelope?.Error ?? "Privacy scan failed");
        return result;
    }

    public List<PackStatus> ListPacks()
        => Invoke<List<PackStatus>>("packs_list", new { bundled_packs_dir = BundledPacksDir });
    public Task<PackInstallResult> InstallPackAsync(string zipPath, string? expectedId = null)
        => InvokeAsync<PackInstallResult>("pack_install", new { zip_path = zipPath, expected_id = expectedId, bundled_packs_dir = BundledPacksDir });
    public Task<List<PackStatus>> RemovePackAsync(string packId)
        => InvokeAsync<List<PackStatus>>("pack_remove", new { pack_id = packId, bundled_packs_dir = BundledPacksDir });
    public Task<ImageTranslateFileResult> TranslateImageFileAsync(string pngPath, string? providerId = null, string? targetLang = null)
        => InvokeAsync<ImageTranslateFileResult>("translate_image_file", new { png_path = pngPath, provider_id = providerId, target_lang = targetLang, bundled_packs_dir = BundledPacksDir });
    public void CopyImageFileToClipboard(string pngPath) => InvokeVoid("copy_image_file_to_clipboard", new { png_path = pngPath });
    public string SaveImageFileToDesktop(string pngPath) => Invoke<string>("save_image_file_to_desktop", new { png_path = pngPath });
    public Task<DevInspectResult> DevInspectTextAsync(string text) => InvokeAsync<DevInspectResult>("dev_inspect_text", new { text });
    public Task<List<IdentifierVariant>> DevIdentifierCasesAsync(string text) => InvokeAsync<List<IdentifierVariant>>("dev_identifier_cases", new { text });
    public Task<TextDiffResult> DevDiffTextAsync(string left, string right, bool semanticJson = true)
        => InvokeAsync<TextDiffResult>("dev_diff_text", new { left, right, semantic_json = semanticJson });
    public Task<string> DevDiffPatchAsync(string left, string right, bool semanticJson)
        => InvokeAsync<string>("dev_diff_patch", new { left, right, semantic_json = semanticJson });
    public Task<GeneratedQrPng> DevGenerateQrPngAsync(string text, uint? size = null)
        => InvokeAsync<GeneratedQrPng>("dev_generate_qr_png", new { text, size });
    public RecorderStatus GetRecorderStatus()
        => Invoke<RecorderStatus>("recorder_status", new { helper_dir = AppContext.BaseDirectory });
    public Task<RecorderStatus> StartRecorderAsync(
        int x,
        int y,
        uint width,
        uint height,
        string format = "mp4",
        uint? fps = null,
        uint? maxEdge = null,
        bool showCursor = true)
        => InvokeAsync<RecorderStatus>("recorder_start", new
        {
            x,
            y,
            width,
            height,
            format,
            fps,
            max_edge = maxEdge,
            show_cursor = showCursor,
            helper_dir = AppContext.BaseDirectory
        });
    public Task<RecorderFinishResult> StopRecorderAsync()
        => InvokeAsync<RecorderFinishResult>("recorder_stop");
    public void CancelRecorder() => InvokeVoid("recorder_cancel");

    public ScrollStartResult StartScrollCapture(uint? maxHeight = null)
        => Invoke<ScrollStartResult>("scroll_start", maxHeight is null ? null : new { max_height = maxHeight });

    public ScrollTickResult PushScrollBgra(
        ulong sessionId,
        IntPtr bgraPtr,
        nuint bufferLen,
        uint width,
        uint height,
        uint stride,
        bool includePreview = true)
    {
        string raw;
        _handleLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            var ptr = PinClipNative.pinclip_scroll_push_bgra_v2(
                _handle, sessionId, bgraPtr, bufferLen, width, height, stride, includePreview);
            raw = PinClipNative.ReadAndFreeUtf8(ptr);
        }
        finally
        {
            _handleLock.ExitReadLock();
        }

        var env = JsonSerializer.Deserialize<FfiEnvelope<ScrollTickResult>>(raw, JsonOptions)
            ?? throw new InvalidOperationException("Invalid FFI response for scroll_push_bgra_v2.");
        if (!env.Ok)
        {
            throw new InvalidOperationException(env.Error ?? "PinClip core error in scroll_push_bgra_v2.");
        }
        return env.Data!;
    }

    public Task<ScrollFinishResult> FinishScrollCaptureAsync(ulong? sessionId = null)
        => InvokeAsync<ScrollFinishResult>("scroll_finish", sessionId is null ? null : new { session_id = sessionId });

    public void CancelScrollCapture(ulong? sessionId = null)
        => InvokeVoid("scroll_cancel", sessionId is null ? null : new { session_id = sessionId });

    public void TrimMemory() => InvokeVoid("trim_memory");

    public void Dispose()
    {
        _handleLock.EnterWriteLock();
        try
        {
            if (_disposed) return;
            _disposed = true;
            if (_handle != IntPtr.Zero)
            {
                PinClipNative.pinclip_set_event_callback(_handle, null, IntPtr.Zero);
                PinClipNative.pinclip_destroy(_handle);
                _handle = IntPtr.Zero;
            }
        }
        finally
        {
            _handleLock.ExitWriteLock();
        }
        // Late callbacks may still enter the lock to observe _disposed.
        // Disposing the lock itself races those callers and repeated Dispose calls.
    }
}
