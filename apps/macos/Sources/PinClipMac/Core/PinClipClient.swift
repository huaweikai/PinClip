import AppKit
import Foundation
import CPinClipFFI

struct ClipboardSettings: Codable, Equatable {
    var ignore_concealed: Bool
    var ignore_secrets: Bool
    var ignored_apps: [String]
    var index_image_ocr: Bool
    var max_items: UInt32
    var retention_days: UInt32

    init(
        ignore_concealed: Bool = true,
        ignore_secrets: Bool = false,
        ignored_apps: [String] = [],
        index_image_ocr: Bool = false,
        max_items: UInt32 = 500,
        retention_days: UInt32 = 30
    ) {
        self.ignore_concealed = ignore_concealed
        self.ignore_secrets = ignore_secrets
        self.ignored_apps = ignored_apps
        self.index_image_ocr = index_image_ocr
        self.max_items = max_items
        self.retention_days = retention_days
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ignore_concealed = try c.decodeIfPresent(Bool.self, forKey: .ignore_concealed) ?? true
        ignore_secrets = try c.decodeIfPresent(Bool.self, forKey: .ignore_secrets) ?? false
        ignored_apps = try c.decodeIfPresent([String].self, forKey: .ignored_apps) ?? []
        index_image_ocr = try c.decodeIfPresent(Bool.self, forKey: .index_image_ocr) ?? false
        max_items = try c.decodeIfPresent(UInt32.self, forKey: .max_items) ?? 500
        retention_days = try c.decodeIfPresent(UInt32.self, forKey: .retention_days) ?? 30
    }
}

struct KnownAppItem: Codable, Equatable, Identifiable {
    let id: String
    let name: String
}

struct AppSettingsSnapshot: Codable, Equatable {
    var language: String
    var theme: String
    var motion_level: String?
    var pin_focus_glow: Bool?
    var privacy_redact_avatars: Bool?
    var clipboard: ClipboardSettings
    var resolved_locale: String

    var resolvedMotionLevel: String { motion_level ?? "full" }
    var resolvedPinFocusGlow: Bool { pin_focus_glow ?? true }
    var resolvedPrivacyRedactAvatars: Bool { privacy_redact_avatars ?? true }
}

struct ShortcutConfig: Codable, Equatable {
    var clipboard: String
    var screenshot: String
    var translate: String
    var pin_clipboard: String

    init(
        clipboard: String = "Alt+V",
        screenshot: String = "Alt+A",
        translate: String = "Alt+T",
        pin_clipboard: String = "Alt+P"
    ) {
        self.clipboard = clipboard
        self.screenshot = screenshot
        self.translate = translate
        self.pin_clipboard = pin_clipboard
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clipboard = try c.decodeIfPresent(String.self, forKey: .clipboard) ?? "Alt+V"
        screenshot = try c.decodeIfPresent(String.self, forKey: .screenshot) ?? "Alt+A"
        translate = try c.decodeIfPresent(String.self, forKey: .translate) ?? "Alt+T"
        pin_clipboard = try c.decodeIfPresent(String.self, forKey: .pin_clipboard) ?? "Alt+P"
    }
}

struct ClipItem: Codable, Identifiable, Equatable {
    let id: Int64
    let kind: String
    let content: String
    let image_path: String?
    let thumbnail_path: String?
    let image_width: UInt32?
    let image_height: UInt32?
    let pinned: Bool
    let created_at: Int64
    let updated_at: Int64
    let visual_kind: String?
    let preview_text: String?
    let char_count: UInt32?
    let color_rgba: [UInt8]?
    let url_host: String?
    let source_app: String?
    let source_app_name: String?
    let content_truncated: Bool?
    let ocr_text: String?
    let note: String?
    let tags: [String]?
    let has_placeholders: Bool?
    let file_paths: [String]?

    var isImage: Bool { kind == "image" }
    var isFile: Bool { kind == "file" }
    var isContentTruncated: Bool { content_truncated == true }
    var hasDynamicPlaceholders: Bool { has_placeholders == true }
}

struct PasteResult: Codable {
    let pasted: Bool
    let needs_permission: Bool
}

enum PasteStackOrder: String, Codable, Equatable {
    case fifo
    case lifo
}

struct PasteStackEntry: Codable, Equatable {
    let item_id: Int64
    let kind: String
    let preview: String
    let image_width: UInt32?
    let image_height: UInt32?
}

struct PasteStackSnapshot: Codable, Equatable {
    let active: Bool
    let recording: Bool
    let order: PasteStackOrder
    let count: Int
    let next_item: PasteStackEntry?
    let items: [PasteStackEntry]
}

struct PasteStackPasteResult: Codable {
    let popped: Bool
    let pasted: Bool
    let needs_permission: Bool
    let snapshot: PasteStackSnapshot
}

struct BackupConfig: Codable, Equatable {
    var provider: String
    var url: String
    var username: String
    var password: String
    var remote_dir: String
    var include_images: Bool
    var save_passphrase: Bool
    var auto_enabled: Bool
    var auto_interval_minutes: Int
    var version_count: Int

    private enum CodingKeys: String, CodingKey {
        case provider, url, username, password, remote_dir, include_images
        case save_passphrase, auto_enabled, auto_interval_minutes, version_count
    }

    init(
        provider: String = "webdav",
        url: String,
        username: String,
        password: String,
        remote_dir: String,
        include_images: Bool,
        save_passphrase: Bool = false,
        auto_enabled: Bool = false,
        auto_interval_minutes: Int = 1440,
        version_count: Int = 5
    ) {
        self.provider = provider
        self.url = url
        self.username = username
        self.password = password
        self.remote_dir = remote_dir
        self.include_images = include_images
        self.save_passphrase = save_passphrase
        self.auto_enabled = auto_enabled
        self.auto_interval_minutes = auto_interval_minutes
        self.version_count = version_count
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decodeIfPresent(String.self, forKey: .provider) ?? "webdav"
        url = try container.decode(String.self, forKey: .url)
        username = try container.decode(String.self, forKey: .username)
        password = try container.decode(String.self, forKey: .password)
        remote_dir = try container.decode(String.self, forKey: .remote_dir)
        include_images = try container.decode(Bool.self, forKey: .include_images)
        save_passphrase = try container.decodeIfPresent(Bool.self, forKey: .save_passphrase) ?? false
        auto_enabled = try container.decodeIfPresent(Bool.self, forKey: .auto_enabled) ?? false
        auto_interval_minutes = try container.decodeIfPresent(Int.self, forKey: .auto_interval_minutes) ?? 1440
        version_count = try container.decodeIfPresent(Int.self, forKey: .version_count) ?? 5
    }
}

struct IcloudBackupStatus: Codable, Equatable {
    let available: Bool
    let dir: String
}

struct BackupStateSnapshot: Codable, Equatable {
    let last_success_at_ms: Int64?
    let last_attempt_at_ms: Int64?
    let last_fingerprint: String?
    let last_error: String?
    let last_error_at_ms: Int64?
    let has_saved_passphrase: Bool
}

struct BackupVersion: Codable, Identifiable, Equatable {
    let name: String
    let created_at_ms: Int64?
    let size: UInt64?
    let latest: Bool

    var id: String { name }
}

struct AutoBackupOutcome: Codable {
    let ran: Bool
    let status: String
    let reason: String?
    let result: BackupRunResult?
    let error: String?
}

struct BackupRunResult: Codable {
    let bytes: UInt64
    let encrypted: Bool
    let include_images: Bool
    let image_count: Int
}

struct BackupRestoreResult: Codable {
    let restored_settings: Bool
    let restored_shortcuts: Bool
    let restored_plugins: Bool
    let restored_clipboard: Bool
    let restored_images: Int
    let safety_path: String?
}

struct DevInsight: Codable, Equatable {
    let kind: String
    let status: String?
    let label_key: String
    let value: String
}

struct DevTransform: Codable, Identifiable, Equatable {
    let id: String
    let output: String
}

struct DevInspectResult: Codable, Equatable {
    let insights: [DevInsight]
    let transforms: [DevTransform]
}

struct IdentifierVariant: Codable, Identifiable, Equatable {
    let style: String
    let value: String
    var id: String { style }
}

struct PluginSelectOption: Codable, Equatable {
    let label: String
    let value: String
}

struct PluginFieldSpec: Codable, Identifiable, Equatable {
    var id: String { key }
    let key: String
    let label: String
    let field_type: String
    let required: Bool
    let default_value: String?
    let placeholder: String?
    let description: String?
    let options: [PluginSelectOption]?
}

struct TranslatorPluginView: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let version: String
    let author: String
    let description: String
    let builtin: Bool
    let enabled: Bool
    let configured: Bool
    let is_default: Bool
    let priority: Int
    let config_schema: [PluginFieldSpec]
    let config: [String: String]
    let custom_spec_json: String?
    let is_llm: Bool?

    var isLlm: Bool { is_llm ?? false }
}

struct GlossaryEntry: Codable, Equatable, Identifiable {
    let source: String
    let target: String

    var id: String { source }
}

struct MultiTranslateItem: Codable, Equatable, Identifiable {
    let provider_id: String
    let provider_name: String
    let translated_text: String?
    let detected_source_lang: String?
    let resolved_target_lang: String
    let duration_ms: UInt64
    let error: String?

    var id: String { provider_id }
}

struct MultiTranslateResponse: Codable, Equatable {
    let results: [MultiTranslateItem]
    let detected_source_lang: String?
    let resolved_target_lang: String
}

struct TranslateStreamStartResult: Codable {
    let job_id: UInt64
}

struct TranslateStreamSnapshot: Codable {
    let job_id: UInt64
    let status: String
    let text: String
    let provider_id: String?
    let detected_source_lang: String?
    let resolved_target_lang: String?
    let fallback_from: String?
    let dictionary: DictionaryEntry?
    let history_id: Int64?
    let history_starred: Bool?
    let error: String?
}

struct DictionaryPosGroup: Codable, Equatable, Identifiable {
    let pos: String
    let terms: [String]

    var id: String { pos }
}

struct DictionaryEntry: Codable, Equatable {
    let phonetic: String?
    let target_phonetic: String?
    let groups: [DictionaryPosGroup]

    var isEmpty: Bool {
        (phonetic?.isEmpty ?? true) && (target_phonetic?.isEmpty ?? true) && groups.isEmpty
    }
}

struct TranslateResponse: Codable {
    let provider_id: String
    let translated_text: String
    let detected_source_lang: String?
    let resolved_target_lang: String
    let fallback_from: String?
    let dictionary: DictionaryEntry?
    let history_id: Int64?
    let history_starred: Bool?
}

struct PluginDebugLogEntry: Codable, Identifiable, Equatable {
    let id: UInt64
    let timestamp_ms: Int64
    let plugin_id: String
    let plugin_name: String
    let stage: String
    let method: String
    let url: String
    let headers: [String: String]
    let request_body: String?
    let status: UInt16?
    let duration_ms: UInt64
    let response_body: String?
    let error: String?
}

struct PluginDebugLogState: Codable, Equatable {
    let enabled: Bool
    let logs: [PluginDebugLogEntry]
}

struct TranslateHistoryItem: Codable, Identifiable, Equatable {
    let id: Int64
    let source_text: String
    let translated_text: String
    let source_lang: String?
    let target_lang: String
    let provider_id: String
    let created_at: Int64
    let starred: Bool

    init(
        id: Int64,
        source_text: String,
        translated_text: String,
        source_lang: String?,
        target_lang: String,
        provider_id: String,
        created_at: Int64,
        starred: Bool = false
    ) {
        self.id = id
        self.source_text = source_text
        self.translated_text = translated_text
        self.source_lang = source_lang
        self.target_lang = target_lang
        self.provider_id = provider_id
        self.created_at = created_at
        self.starred = starred
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int64.self, forKey: .id)
        source_text = try c.decode(String.self, forKey: .source_text)
        translated_text = try c.decode(String.self, forKey: .translated_text)
        source_lang = try c.decodeIfPresent(String.self, forKey: .source_lang)
        target_lang = try c.decode(String.self, forKey: .target_lang)
        provider_id = try c.decode(String.self, forKey: .provider_id)
        created_at = try c.decode(Int64.self, forKey: .created_at)
        starred = try c.decodeIfPresent(Bool.self, forKey: .starred) ?? false
    }
}

struct OcrBlock: Codable, Identifiable, Equatable {
    var id: String { "\(x)-\(y)-\(text)" }
    let text: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let bg_color: String
    let text_color: String
}

struct OcrTableResult: Codable, Equatable {
    let rows: Int
    let cols: Int
    let tsv: String
    let markdown: String
}

struct PrivacyRegion: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let kind: String
}

struct PrivacyScanResult: Decodable {
    enum Status: String, Decodable {
        case skipped, completed, unavailable, failed
    }

    let needs_pixels: Bool
    let regions: [PrivacyRegion]
    let ocr: Status
    let ner: Status
    let chat: Status
    let faces: Status

    var hasFailure: Bool {
        [ocr, ner, chat, faces].contains(.failed)
    }
}

struct PackStatus: Codable, Equatable, Identifiable {
    let id: String
    let installed: Bool
    let version: String?
    let source: String?
    let pack_dir: String?
    let can_remove: Bool
    let error: String?
}

struct PackInstallResult: Codable, Equatable {
    let installed: PackStatus
    let packs: [PackStatus]
}

struct TranslatedBlock: Codable, Identifiable, Equatable {
    var id: String { "\(x)-\(y)-\(original)" }
    let original: String
    let translated: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let bg_color: String
    let text_color: String
}

struct ImageTranslateFileResult: Codable {
    let png_path: String
    let image_width: UInt32
    let image_height: UInt32
    let provider_id: String
    let detected_source_lang: String?
    let resolved_target_lang: String
    let fallback_from: String?
    let blocks: [TranslatedBlock]
}

struct RetranslateBlocksResult: Codable {
    let blocks: [TranslatedBlock]
    let provider_id: String
    let detected_source_lang: String?
    let resolved_target_lang: String
    let fallback_from: String?
}

struct DiffSpan: Codable, Equatable {
    let text: String
    let changed: Bool
}

struct DiffLine: Codable, Equatable {
    let kind: String
    let left_line: Int?
    let right_line: Int?
    let text: String
    let spans: [DiffSpan]
}

struct TextDiffResult: Codable, Equatable {
    let identical: Bool
    let can_semantic_json: Bool
    let semantic_json_applied: Bool
    let added_lines: Int
    let removed_lines: Int
    let unchanged_lines: Int
    let lines: [DiffLine]
    let truncated: Bool
}

struct GeneratedQrPng: Codable, Equatable {
    let png_path: String
    let width: UInt32
    let height: UInt32
}

struct RecorderStatus: Codable, Equatable {
    let available: Bool
    let recording: Bool
    let elapsed_ms: UInt64
    let frames: UInt64
    let format: String?
    let output_path: String?
}

struct RecorderFinishResult: Codable, Equatable {
    let path: String
    let duration_ms: UInt64
    let frames: UInt64
    let bytes: UInt64
    let format: String
}

struct ScrollStartResult: Codable, Equatable {
    let session_id: UInt64
    let max_height: UInt32
}

struct ScrollTickResult: Codable, Equatable {
    let status: String
    let session_id: UInt64
    let width: UInt32
    let height: UInt32
    let added_rows: UInt32
    let frames: UInt32
    let preview_png_b64: String?
}

struct ScrollFinishResult: Codable, Equatable {
    let png_path: String
    let width: UInt32
    let height: UInt32
    let frames: UInt32
}

struct SystemPermissionsStatus: Codable, Equatable {
    let platform: String
    let accessibility: Bool
    let screen_recording: Bool
}

struct LanguageChangeResponse: Codable {
    let language: String
    let resolved_locale: String
}

private struct FfiEnvelope<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let error: String?
}

private struct FfiVoidEnvelope: Decodable {
    let ok: Bool
    let error: String?
}

enum PinClipCoreError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let msg): return msg
        }
    }
}

enum PinClipCoreEvent: String {
    case clipboardChanged = "clipboard:changed"
    case pasteStackChanged = "clipboard:stack-changed"
    case pluginsChanged = "translate:plugins-changed"
    case historyChanged = "translate:history-changed"
    case pluginDebugLogChanged = "translate:debug-log-changed"
    case translateStreamUpdated = "translate:stream-updated"
    case shortcutsChanged = "shortcuts:changed"
    case languageChanged = "app:language-changed"
    case themeChanged = "app:theme-changed"
    case motionChanged = "app:motion-changed"
    case pinGlowChanged = "app:pin-glow-changed"
    case privacyAvatarsChanged = "app:privacy-avatars-changed"
}

/// Thread-safe Swift wrapper around the statically linked Rust `pinclip_ffi` core.
/// Uses a POSIX reader-writer lock (`pthread_rwlock_t`) so concurrent FFI calls share read access
/// while `shutdown()` acquires exclusive write access and drains every in-flight call before
/// `pinclip_destroy` runs (P1-6).
final class PinClipClient: ObservableObject {
    private var handleRWLock: pthread_rwlock_t
    private var handle: OpaquePointer?

    @Published private(set) var clipboardVersion: Int = 0
    @Published private(set) var pasteStackVersion: Int = 0
    @Published private(set) var pluginsVersion: Int = 0
    @Published private(set) var historyVersion: Int = 0
    @Published private(set) var shortcutsVersion: Int = 0
    @Published private(set) var languageVersion: Int = 0
    @Published private(set) var themeVersion: Int = 0
    @Published private(set) var motionVersion: Int = 0
    @Published private(set) var pinGlowVersion: Int = 0

    var onEvent: ((PinClipCoreEvent) -> Void)?

    init(dataDir: String? = nil) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let created = pinclip_create(dataDir, &errPtr)
        guard let created else {
            let msg = errPtr.map { ptr -> String in
                defer { pinclip_string_free(ptr) }
                return String(cString: ptr)
            } ?? "Failed to initialize pinclip-core"
            throw PinClipCoreError.message(msg)
        }
        handleRWLock = pthread_rwlock_t()
        pthread_rwlock_init(&handleRWLock, nil)
        self.handle = created

        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()
        pinclip_set_event_callback(created, { eventNamePtr, userData in
            guard let eventNamePtr, let userData else { return }
            let rawName = String(cString: eventNamePtr)
            guard let event = PinClipCoreEvent(rawValue: rawName) else { return }
            let client = Unmanaged<PinClipClient>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { [weak client] in
                guard let client else { return }
                client.handleMainThreadEvent(event)
            }
        }, unmanagedSelf)
    }

    deinit {
        shutdown()
        pthread_rwlock_destroy(&handleRWLock)
    }

    func shutdown() {
        pthread_rwlock_wrlock(&handleRWLock)
        defer { pthread_rwlock_unlock(&handleRWLock) }
        guard let current = handle else { return }
        handle = nil
        pinclip_set_event_callback(current, nil, nil)
        pinclip_destroy(current)
    }

    private func withReadHandle<R>(_ body: (OpaquePointer) throws -> R) throws -> R {
        pthread_rwlock_rdlock(&handleRWLock)
        defer { pthread_rwlock_unlock(&handleRWLock) }
        guard let current = handle else {
            throw PinClipCoreError.message("Core handle destroyed")
        }
        return try body(current)
    }

    private func handleMainThreadEvent(_ event: PinClipCoreEvent) {
        switch event {
        case .clipboardChanged:
            clipboardVersion &+= 1
        case .pasteStackChanged:
            pasteStackVersion &+= 1
        case .pluginsChanged:
            pluginsVersion &+= 1
        case .historyChanged:
            historyVersion &+= 1
        case .pluginDebugLogChanged:
            break
        case .translateStreamUpdated:
            break
        case .shortcutsChanged:
            shortcutsVersion &+= 1
        case .languageChanged:
            languageVersion &+= 1
        case .themeChanged:
            themeVersion &+= 1
        case .motionChanged:
            motionVersion &+= 1
        case .pinGlowChanged:
            pinGlowVersion &+= 1
        case .privacyAvatarsChanged:
            break
        }
        onEvent?(event)
    }

    func startClipboardWatcher() {
        try? withReadHandle { current in
            pinclip_start_clipboard_watcher(current)
        }
    }

    func stopClipboardWatcher() {
        try? withReadHandle { current in
            pinclip_stop_clipboard_watcher(current)
        }
    }

    private func rawInvoke(_ action: String, payload: [String: Any]) throws -> Data {
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"

        return try withReadHandle { current in
            guard let respPtr = pinclip_invoke(current, action, jsonStr) else {
                throw PinClipCoreError.message("Null response from pinclip_invoke(\(action))")
            }
            defer { pinclip_string_free(respPtr) }
            return Data(String(cString: respPtr).utf8)
        }
    }

    func invoke<T: Decodable>(_ action: String, payload: [String: Any] = [:]) throws -> T {
        let data = try rawInvoke(action, payload: payload)
        let decoded = try JSONDecoder().decode(FfiEnvelope<T>.self, from: data)
        if !decoded.ok {
            throw PinClipCoreError.message(decoded.error ?? "Unknown error in \(action)")
        }
        guard let value = decoded.data else {
            throw PinClipCoreError.message("Missing data in response for \(action)")
        }
        return value
    }

    func invokeOptional<T: Decodable>(_ action: String, payload: [String: Any] = [:]) throws -> T? {
        let data = try rawInvoke(action, payload: payload)
        let decoded = try JSONDecoder().decode(FfiEnvelope<T>.self, from: data)
        if !decoded.ok {
            throw PinClipCoreError.message(decoded.error ?? "Unknown error in \(action)")
        }
        return decoded.data
    }

    func invokeVoid(_ action: String, payload: [String: Any] = [:]) throws {
        let data = try rawInvoke(action, payload: payload)
        let decoded = try JSONDecoder().decode(FfiVoidEnvelope.self, from: data)
        if !decoded.ok {
            throw PinClipCoreError.message(decoded.error ?? "Unknown error in \(action)")
        }
    }

    // MARK: - App & System

    func getDataDir() throws -> String { try invoke("get_data_dir") }
    func getAppSettings() throws -> AppSettingsSnapshot { try invoke("get_app_settings") }

    @discardableResult
    func setLanguage(_ language: String) throws -> LanguageChangeResponse {
        try invoke("set_language", payload: ["language": language])
    }

    @discardableResult
    func setTheme(_ theme: String) throws -> String {
        try invoke("set_theme", payload: ["theme": theme])
    }

    @discardableResult
    func setMotionLevel(_ level: String) throws -> String {
        try invoke("set_motion_level", payload: ["motion_level": level])
    }

    @discardableResult
    func setPinFocusGlow(_ enabled: Bool) throws -> Bool {
        try invoke("set_pin_focus_glow", payload: ["enabled": enabled])
    }

    @discardableResult
    func setPrivacyRedactAvatars(_ enabled: Bool) throws -> Bool {
        try invoke("set_privacy_redact_avatars", payload: ["enabled": enabled])
    }

    @discardableResult
    func saveClipboardSettings(_ settings: ClipboardSettings) throws -> ClipboardSettings {
        try invoke("save_clipboard_settings", payload: [
            "ignore_concealed": settings.ignore_concealed,
            "ignore_secrets": settings.ignore_secrets,
            "ignored_apps": settings.ignored_apps,
            "index_image_ocr": settings.index_image_ocr,
            "max_items": settings.max_items,
            "retention_days": settings.retention_days
        ])
    }

    func getPermissions(promptAccessibility: Bool = false, promptScreen: Bool = false) throws -> SystemPermissionsStatus {
        try invoke("get_system_permissions", payload: [
            "prompt_accessibility": promptAccessibility,
            "prompt_screen": promptScreen
        ])
    }

    // MARK: - Shortcuts

    func getShortcuts() throws -> ShortcutConfig { try invoke("get_shortcuts") }

    @discardableResult
    func saveShortcuts(_ config: ShortcutConfig) throws -> ShortcutConfig {
        try invoke("save_shortcuts", payload: [
            "clipboard": config.clipboard,
            "screenshot": config.screenshot,
            "translate": config.translate
        ])
    }

    @discardableResult
    func resetShortcuts() throws -> ShortcutConfig { try invoke("reset_shortcuts") }

    // MARK: - Backup (WebDAV / iCloud Drive)

    func getBackupConfig() throws -> BackupConfig { try invoke("backup_get_config") }

    func getIcloudBackupStatus() throws -> IcloudBackupStatus { try invoke("backup_icloud_status") }

    func getBackupState() throws -> BackupStateSnapshot { try invoke("backup_get_state") }

    func listBackupVersions() throws -> [BackupVersion] { try invoke("backup_list_versions") }

    func autoBackupTick() throws -> AutoBackupOutcome { try invoke("backup_auto_tick") }

    @discardableResult
    func saveBackupConfig(_ config: BackupConfig, passphrase: String? = nil) throws -> BackupConfig {
        var payload: [String: Any] = [
            "provider": config.provider,
            "url": config.url,
            "username": config.username,
            "password": config.password,
            "remote_dir": config.remote_dir,
            "include_images": config.include_images,
            "save_passphrase": config.save_passphrase,
            "auto_enabled": config.auto_enabled,
            "auto_interval_minutes": config.auto_interval_minutes,
            "version_count": config.version_count
        ]
        if let passphrase, !passphrase.isEmpty { payload["passphrase"] = passphrase }
        return try invoke("backup_save_config", payload: payload)
    }

    func runBackup(passphrase: String?) throws -> BackupRunResult {
        var payload: [String: Any] = [:]
        if let passphrase, !passphrase.isEmpty { payload["passphrase"] = passphrase }
        return try invoke("backup_run", payload: payload)
    }

    func restoreBackup(passphrase: String?, version: String? = nil) throws -> BackupRestoreResult {
        var payload: [String: Any] = [:]
        if let passphrase, !passphrase.isEmpty { payload["passphrase"] = passphrase }
        if let version, !version.isEmpty { payload["version"] = version }
        return try invoke("backup_restore", payload: payload)
    }

    // MARK: - Clipboard

    func listClipboard(query: String = "", filter: String = "all", limit: Int = 80, summaryOnly: Bool = true) throws -> [ClipItem] {
        try invoke("clipboard_list", payload: [
            "query": query,
            "filter": filter,
            "limit": limit,
            "include_thumbnail_data_url": false,
            "summary_only": summaryOnly
        ])
    }

    func listKnownClipboardApps() throws -> [KnownAppItem] {
        try invoke("clipboard_list_known_apps")
    }

    func getClipboardContent(id: Int64) throws -> String {
        try invoke("clipboard_get_content", payload: ["id": id])
    }

    func captureFrontmostApp() { try? invokeVoid("clipboard_capture_frontmost") }
    func restorePreviousApp() { try? invokeVoid("clipboard_restore_previous") }

    func copyClipboardItem(id: Int64, autoPaste: Bool = true) throws -> PasteResult {
        try invoke("clipboard_copy_item", payload: ["id": id, "auto_paste": autoPaste])
    }

    @discardableResult
    func copyClipboardText(_ text: String, autoPaste: Bool = true) throws -> PasteResult {
        try invoke("clipboard_copy_text", payload: ["text": text, "auto_paste": autoPaste])
    }

    @discardableResult
    func copyClipboardFilePaths(id: Int64, autoPaste: Bool = true) throws -> PasteResult {
        try invoke("clipboard_copy_file_paths", payload: ["id": id, "auto_paste": autoPaste])
    }

    @discardableResult
    func updateClipboardSnippet(id: Int64, note: String?, content: String?) throws -> ClipItem {
        var payload: [String: Any] = ["id": id]
        if let note { payload["note"] = note }
        if let content { payload["content"] = content }
        return try invoke("clipboard_update_snippet", payload: payload)
    }

    func togglePin(id: Int64) throws -> Bool { try invoke("clipboard_toggle_pin", payload: ["id": id]) }
    func deleteItem(id: Int64) throws { try invokeVoid("clipboard_delete", payload: ["id": id]) }
    func clearUnpinned() throws { try invokeVoid("clipboard_clear_unpinned") }

    // MARK: - Paste Stack

    func noteClipboardAppDeactivation(id: String, name: String, changeCount: Int) {
        try? invokeVoid("clipboard_note_app_deactivation", payload: [
            "id": id, "name": name, "change_count": changeCount
        ])
    }

    func pasteStackState() throws -> PasteStackSnapshot { try invoke("paste_stack_state") }
    @discardableResult
    func pasteStackStart() throws -> PasteStackSnapshot { try invoke("paste_stack_start") }
    @discardableResult
    func pasteStackStop() throws -> PasteStackSnapshot { try invoke("paste_stack_stop") }
    @discardableResult
    func pasteStackSetRecording(_ recording: Bool) throws -> PasteStackSnapshot {
        try invoke("paste_stack_set_recording", payload: ["recording": recording])
    }
    @discardableResult
    func pasteStackSetOrder(_ order: PasteStackOrder) throws -> PasteStackSnapshot {
        try invoke("paste_stack_set_order", payload: ["order": order.rawValue])
    }
    @discardableResult
    func pasteStackEnqueue(id: Int64) throws -> PasteStackSnapshot {
        try invoke("paste_stack_enqueue", payload: ["id": id])
    }
    @discardableResult
    func pasteStackSkip() throws -> PasteStackSnapshot { try invoke("paste_stack_skip") }
    @discardableResult
    func pasteStackClear() throws -> PasteStackSnapshot { try invoke("paste_stack_clear") }
    @discardableResult
    func pasteStackPasteNext(autoPaste: Bool = true) throws -> PasteStackPasteResult {
        try invoke("paste_stack_paste_next", payload: ["auto_paste": autoPaste])
    }

    func captureSelectedText() -> String? {
        try? invoke("capture_selected_text")
    }

    // MARK: - Translation & OCR

    func listPlugins() throws -> [TranslatorPluginView] { try invoke("list_translator_plugins") }

    func setPluginEnabled(id: String, enabled: Bool) throws -> [TranslatorPluginView] {
        try invoke("translate_set_plugin_enabled", payload: ["id": id, "enabled": enabled])
    }

    func setPluginDefault(id: String) throws -> [TranslatorPluginView] {
        try invoke("translate_set_plugin_default", payload: ["id": id])
    }

    func movePlugin(id: String, direction: String) throws -> [TranslatorPluginView] {
        try invoke("translate_move_plugin", payload: ["id": id, "direction": direction])
    }

    func savePluginConfig(id: String, config: [String: String]) throws -> [TranslatorPluginView] {
        try invoke("translate_save_plugin_config", payload: ["id": id, "config": config])
    }

    func installCustomPlugin(specJson: String) throws -> [TranslatorPluginView] {
        try invoke("translate_install_custom_plugin", payload: ["spec_json": specJson])
    }

    func deleteCustomPlugin(id: String) throws -> [TranslatorPluginView] {
        try invoke("translate_delete_custom_plugin", payload: ["id": id])
    }

    func reloadPlugins() throws -> [TranslatorPluginView] { try invoke("translate_reload_plugins") }
    func getPluginsDir() throws -> String { try invoke("translate_get_plugins_dir") }

    func getPluginDebugLogState() throws -> PluginDebugLogState {
        try invoke("translate_debug_log_state")
    }

    func setPluginDebugLogging(enabled: Bool) throws -> PluginDebugLogState {
        try invoke("translate_set_debug_logging", payload: ["enabled": enabled])
    }

    func clearPluginDebugLogs() throws -> PluginDebugLogState {
        try invoke("translate_clear_debug_logs")
    }

    func listTranslateHistory(
        limit: Int? = nil,
        query: String? = nil,
        starredOnly: Bool = false
    ) throws -> [TranslateHistoryItem] {
        var payload: [String: Any] = ["starred_only": starredOnly]
        if let limit { payload["limit"] = limit }
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["query"] = query
        }
        return try invoke("translate_history_list", payload: payload)
    }

    @discardableResult
    func toggleTranslateHistoryStar(id: Int64) throws -> Bool {
        try invoke("translate_history_toggle_star", payload: ["id": id])
    }

    func deleteTranslateHistoryItem(id: Int64) throws {
        try invokeVoid("translate_history_delete", payload: ["id": id])
    }

    func clearTranslateHistory(keepStarred: Bool = false) throws {
        try invokeVoid("translate_history_clear", payload: ["keep_starred": keepStarred])
    }

    func exportTranslateHistory(format: String, starredOnly: Bool = false) throws -> String {
        try invoke("translate_history_export", payload: [
            "format": format,
            "starred_only": starredOnly
        ])
    }

    func testProvider(id: String) throws -> TranslateResponse {
        try invoke("translate_test_provider", payload: ["provider_id": id])
    }

    func listGlossary() throws -> [GlossaryEntry] {
        try invoke("translate_glossary_list")
    }

    @discardableResult
    func saveGlossary(_ entries: [GlossaryEntry]) throws -> [GlossaryEntry] {
        let raw = entries.map { ["source": $0.source, "target": $0.target] }
        return try invoke("translate_glossary_save", payload: ["entries": raw])
    }

    func translateText(
        _ text: String,
        providerId: String?,
        targetLang: String,
        scene: String = "standard"
    ) throws -> TranslateResponse {
        var payload: [String: Any] = [
            "text": text,
            "source_lang": "auto",
            "target_lang": targetLang,
            "scene": scene
        ]
        if let providerId { payload["provider_id"] = providerId }
        return try invoke("translate_text", payload: payload)
    }

    func translateTextMulti(
        _ text: String,
        targetLang: String,
        scene: String = "standard",
        providerIds: [String]? = nil
    ) throws -> MultiTranslateResponse {
        var payload: [String: Any] = [
            "text": text,
            "source_lang": "auto",
            "target_lang": targetLang,
            "scene": scene
        ]
        if let providerIds, !providerIds.isEmpty {
            payload["provider_ids"] = providerIds
        }
        return try invoke("translate_text_multi", payload: payload)
    }

    func startTranslateStream(
        _ text: String,
        providerId: String?,
        targetLang: String,
        scene: String = "standard"
    ) throws -> UInt64 {
        var payload: [String: Any] = [
            "text": text,
            "source_lang": "auto",
            "target_lang": targetLang,
            "scene": scene
        ]
        if let providerId { payload["provider_id"] = providerId }
        let res: TranslateStreamStartResult = try invoke("translate_stream_start", payload: payload)
        return res.job_id
    }

    func getTranslateStreamState(jobId: UInt64?) throws -> TranslateStreamSnapshot? {
        var payload: [String: Any] = [:]
        if let jobId { payload["job_id"] = jobId }
        return try invokeOptional("translate_stream_state", payload: payload)
    }

    func cancelTranslateStream() {
        try? invokeVoid("translate_stream_cancel")
    }

    func translateImageFile(_ pngPath: String, providerId: String?, targetLang: String) throws -> ImageTranslateFileResult {
        var extra: [String: Any] = ["png_path": pngPath, "target_lang": targetLang]
        if let providerId { extra["provider_id"] = providerId }
        return try invoke("translate_image_file", payload: Self.packsPayload(extra))
    }

    func retranslateBlocks(
        _ blocks: [TranslatedBlock],
        providerId: String?,
        targetLang: String
    ) throws -> RetranslateBlocksResult {
        let rawBlocks = blocks.map { blk -> [String: Any] in
            [
                "original": blk.original,
                "translated": blk.translated,
                "x": blk.x,
                "y": blk.y,
                "width": blk.width,
                "height": blk.height,
                "bg_color": blk.bg_color,
                "text_color": blk.text_color
            ]
        }
        var payload: [String: Any] = ["blocks": rawBlocks, "target_lang": targetLang]
        if let providerId { payload["provider_id"] = providerId }
        return try invoke("translate_retranslate_blocks", payload: payload)
    }

    func ocrImageFile(_ pngPath: String, detailed: Bool = false) throws -> [OcrBlock] {
        try invoke("ocr_image_file", payload: Self.packsPayload(["png_path": pngPath, "detailed": detailed]))
    }

    func ocrBlocksToTable(_ blocks: [OcrBlock]) throws -> OcrTableResult {
        let rawBlocks: [[String: Any]] = blocks.map {
            ["text": $0.text, "x": $0.x, "y": $0.y, "width": $0.width, "height": $0.height]
        }
        return try invoke("ocr_blocks_to_table", payload: ["blocks": rawBlocks])
    }

    func ocrTableFromImageFile(_ pngPath: String) throws -> OcrTableResult {
        try invoke("ocr_table_from_image_file", payload: Self.packsPayload(["png_path": pngPath]))
    }

    func detectQrInImageFile(_ pngPath: String) throws -> [String] {
        try invoke("detect_qr_in_image_file", payload: ["png_path": pngPath])
    }

    static var bundledPacksDir: String? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        return resources.appendingPathComponent("Packs", isDirectory: true).path
    }

    private static func packsPayload(_ extra: [String: Any] = [:]) -> [String: Any] {
        var payload = extra
        if let dir = bundledPacksDir { payload["bundled_packs_dir"] = dir }
        return payload
    }

    func detectPrivacyRegions(
        _ pngPath: String,
        includeText: Bool? = nil,
        includeAvatars: Bool? = nil
    ) throws -> [PrivacyRegion] {
        var extra: [String: Any] = ["png_path": pngPath]
        if let includeText { extra["include_text"] = includeText }
        if let includeAvatars { extra["include_avatars"] = includeAvatars }
        return try invoke("detect_privacy_regions", payload: Self.packsPayload(extra))
    }

    func beginPrivacySelection() throws -> UInt64 {
        try invoke("privacy_begin_selection")
    }

    func endPrivacySelection(_ id: UInt64) {
        try? invokeVoid("privacy_end_selection", payload: ["selection_id": id])
    }

    func scanPrivacySelection(
        _ id: UInt64,
        includeText: Bool,
        includeAvatars: Bool,
        pixels: PrivacyPixels? = nil
    ) throws -> PrivacyScanResult {
        let bytes = pixels?.data ?? Data()
        let data: Data = try withReadHandle { current in
            try bytes.withUnsafeBytes { buffer in
                guard let ptr = pinclip_privacy_scan_bgra(
                    current, id, pixels == nil ? nil : buffer.bindMemory(to: UInt8.self).baseAddress,
                    buffer.count, pixels?.width ?? 0, pixels?.height ?? 0,
                    includeText, includeAvatars, Self.bundledPacksDir
                ) else {
                    throw PinClipCoreError.message("Null response from privacy scan")
                }
                defer { pinclip_string_free(ptr) }
                return Data(String(cString: ptr).utf8)
            }
        }
        let envelope = try JSONDecoder().decode(FfiEnvelope<PrivacyScanResult>.self, from: data)
        guard envelope.ok, let result = envelope.data else {
            throw PinClipCoreError.message(envelope.error ?? "Privacy scan failed")
        }
        return result
    }

    func listPacks() throws -> [PackStatus] {
        try invoke("packs_list", payload: Self.packsPayload())
    }

    func installPack(zipPath: String, expectedId: String? = nil) throws -> PackInstallResult {
        var extra: [String: Any] = ["zip_path": zipPath]
        if let expectedId { extra["expected_id"] = expectedId }
        return try invoke("pack_install", payload: Self.packsPayload(extra))
    }

    func removePack(id: String) throws -> [PackStatus] {
        try invoke("pack_remove", payload: Self.packsPayload(["pack_id": id]))
    }

    /// Writes raw PNG bytes directly to macOS `NSPasteboard` without decoding into an
    /// uncompressed RGBA buffer via Rust + arboard (0 decode, 0 large heap spike).
    func copyImageFileToClipboard(_ pngPath: String) throws {
        let pngData = try Data(contentsOf: URL(fileURLWithPath: pngPath))
        var succeeded = false
        let writeToPasteboard = {
            let pb = NSPasteboard.general
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setData(pngData, forType: .png)
            succeeded = pb.writeObjects([item])
        }
        if Thread.isMainThread {
            writeToPasteboard()
        } else {
            DispatchQueue.main.sync(execute: writeToPasteboard)
        }
        if !succeeded {
            throw PinClipCoreError.message("写入图片到剪贴板失败")
        }
    }

    func saveImageFileToDesktop(_ pngPath: String) throws -> String {
        try invoke("save_image_file_to_desktop", payload: ["png_path": pngPath])
    }

    func devInspectText(_ text: String) -> DevInspectResult {
        (try? invoke("dev_inspect_text", payload: ["text": text]))
            ?? DevInspectResult(insights: [], transforms: [])
    }

    func devIdentifierCases(_ text: String) -> [IdentifierVariant] {
        (try? invoke("dev_identifier_cases", payload: ["text": text])) ?? []
    }

    func devDiffText(left: String, right: String, semanticJson: Bool = true) throws -> TextDiffResult {
        try invoke(
            "dev_diff_text",
            payload: ["left": left, "right": right, "semantic_json": semanticJson]
        )
    }

    func devDiffPatch(left: String, right: String, semanticJson: Bool) throws -> String {
        try invoke("dev_diff_patch", payload: ["left": left, "right": right, "semantic_json": semanticJson])
    }

    func devGenerateQrPng(text: String, size: UInt32? = nil) throws -> GeneratedQrPng {
        var payload: [String: Any] = ["text": text]
        if let size { payload["size"] = size }
        return try invoke("dev_generate_qr_png", payload: payload)
    }

    static var helperBinaryDir: String? {
        Bundle.main.executableURL?.deletingLastPathComponent().path
    }

    func recorderStatus() throws -> RecorderStatus {
        var payload: [String: Any] = [:]
        if let dir = Self.helperBinaryDir { payload["helper_dir"] = dir }
        return try invoke("recorder_status", payload: payload)
    }

    func startRecorder(
        x: Int32,
        y: Int32,
        width: UInt32,
        height: UInt32,
        format: String,
        fps: UInt32? = nil,
        scale: Double? = nil,
        maxEdge: UInt32? = nil,
        showCursor: Bool = true
    ) throws -> RecorderStatus {
        var payload: [String: Any] = [
            "x": x,
            "y": y,
            "width": width,
            "height": height,
            "format": format,
            "show_cursor": showCursor
        ]
        if let fps { payload["fps"] = fps }
        if let scale { payload["scale"] = scale }
        if let maxEdge, maxEdge > 0 { payload["max_edge"] = maxEdge }
        if let dir = Self.helperBinaryDir { payload["helper_dir"] = dir }
        return try invoke("recorder_start", payload: payload)
    }

    func stopRecorder() throws -> RecorderFinishResult {
        try invoke("recorder_stop")
    }

    func cancelRecorder() {
        try? invokeVoid("recorder_cancel")
    }

    func startScrollCapture(maxHeight: UInt32? = nil) throws -> ScrollStartResult {
        var payload: [String: Any] = [:]
        if let maxHeight { payload["max_height"] = maxHeight }
        return try invoke("scroll_start", payload: payload)
    }

    func pushScrollBgra(
        sessionId: UInt64,
        bytes: UnsafePointer<UInt8>,
        bufferLen: Int,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        includePreview: Bool = true
    ) throws -> ScrollTickResult {
        let data: Data = try withReadHandle { current in
            guard let ptr = pinclip_scroll_push_bgra_v2(
                current,
                sessionId,
                bytes,
                bufferLen,
                width,
                height,
                stride,
                includePreview
            ) else {
                throw PinClipCoreError.message("Null FFI response for scroll_push_bgra_v2")
            }
            defer { pinclip_string_free(ptr) }
            return Data(String(cString: ptr).utf8)
        }
        let env = try JSONDecoder().decode(FfiEnvelope<ScrollTickResult>.self, from: data)
        if !env.ok {
            throw PinClipCoreError.message(env.error ?? "PinClip core error in scroll_push_bgra_v2")
        }
        guard let out = env.data else {
            throw PinClipCoreError.message("Missing data in scroll_push_bgra_v2 response")
        }
        return out
    }

    func finishScrollCapture(sessionId: UInt64? = nil) throws -> ScrollFinishResult {
        var payload: [String: Any] = [:]
        if let sessionId { payload["session_id"] = sessionId }
        return try invoke("scroll_finish", payload: payload)
    }

    func cancelScrollCapture(sessionId: UInt64? = nil) {
        var payload: [String: Any] = [:]
        if let sessionId { payload["session_id"] = sessionId }
        try? invokeVoid("scroll_cancel", payload: payload)
    }

    func trimMemory() {
        try? invokeVoid("trim_memory")
    }
}
