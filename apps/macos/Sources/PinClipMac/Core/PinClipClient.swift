import Foundation
import CPinClipFFI

struct ClipboardSettings: Codable {
    var ignore_concealed: Bool
    var max_items: UInt32
    var retention_days: UInt32
}

struct AppSettingsSnapshot: Codable {
    var language: String
    var theme: String
    var clipboard: ClipboardSettings
    var resolved_locale: String
}

struct ShortcutConfig: Codable, Equatable {
    var clipboard: String
    var screenshot: String
    var translate: String
    var screenshot_translate: String
}

struct ClipItem: Codable, Identifiable {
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

    var isImage: Bool { kind == "image" }
}

struct PasteResult: Codable {
    let pasted: Bool
    let needs_permission: Bool
}

struct PluginFieldSpec: Codable, Identifiable {
    var id: String { key }
    let key: String
    let label: String
    let field_type: String
    let required: Bool
    let default_value: String?
    let placeholder: String?
    let description: String?
}

struct TranslatorPluginView: Codable, Identifiable {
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
}

struct TranslateResponse: Codable {
    let provider_id: String
    let translated_text: String
    let detected_source_lang: String?
    let resolved_target_lang: String
}

struct TranslatedBlock: Codable, Identifiable {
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
    let blocks: [TranslatedBlock]
}

struct SystemPermissionsStatus: Codable {
    let platform: String
    let accessibility: Bool
    let screen_recording: Bool
}

private struct FfiEnvelope<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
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

final class PinClipClient: ObservableObject {
    private var handle: OpaquePointer?

    @Published var clipboardVersion: Int = 0
    @Published var pluginsVersion: Int = 0
    @Published var shortcutsVersion: Int = 0

    init(dataDir: String? = nil) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let h = pinclip_create(dataDir, &errPtr)
        guard let h else {
            let msg = errPtr.map { ptr -> String in
                defer { pinclip_string_free(ptr) }
                return String(cString: ptr)
            } ?? "Failed to initialize pinclip-core"
            throw PinClipCoreError.message(msg)
        }
        self.handle = h

        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()
        pinclip_set_event_callback(h, { eventNamePtr, userData in
            guard let eventNamePtr, let userData else { return }
            let eventName = String(cString: eventNamePtr)
            let client = Unmanaged<PinClipClient>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                switch eventName {
                case "clipboard:changed":
                    client.clipboardVersion += 1
                case "translate:plugins-changed":
                    client.pluginsVersion += 1
                case "shortcuts:changed":
                    client.shortcutsVersion += 1
                default:
                    break
                }
            }
        }, unmanagedSelf)
    }

    deinit {
        if let handle {
            pinclip_set_event_callback(handle, nil, nil)
            pinclip_destroy(handle)
        }
    }

    func startClipboardWatcher() {
        if let handle { pinclip_start_clipboard_watcher(handle) }
    }

    func invoke<T: Decodable>(_ action: String, payload: [String: Any] = [:]) throws -> T {
        guard let handle else { throw PinClipCoreError.message("Core handle destroyed") }
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"

        guard let respPtr = pinclip_invoke(handle, action, jsonStr) else {
            throw PinClipCoreError.message("Null response from pinclip_invoke")
        }
        defer { pinclip_string_free(respPtr) }
        let raw = String(cString: respPtr)
        let decoded = try JSONDecoder().decode(FfiEnvelope<T>.self, from: Data(raw.utf8))
        if !decoded.ok {
            throw PinClipCoreError.message(decoded.error ?? "Unknown error in \(action)")
        }
        guard let data = decoded.data else {
            throw PinClipCoreError.message("Missing data in response for \(action)")
        }
        return data
    }

    func invokeVoid(_ action: String, payload: [String: Any] = [:]) throws {
        guard let handle else { throw PinClipCoreError.message("Core handle destroyed") }
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
        guard let respPtr = pinclip_invoke(handle, action, jsonStr) else { return }
        defer { pinclip_string_free(respPtr) }
    }

    func getAppSettings() throws -> AppSettingsSnapshot { try invoke("get_app_settings") }
    func getShortcuts() throws -> ShortcutConfig { try invoke("get_shortcuts") }
    func getPermissions(promptAccessibility: Bool = false, promptScreen: Bool = false) throws -> SystemPermissionsStatus {
        try invoke("get_system_permissions", payload: [
            "prompt_accessibility": promptAccessibility,
            "prompt_screen": promptScreen
        ])
    }

    func listClipboard(query: String = "", filter: String = "all") throws -> [ClipItem] {
        try invoke("clipboard_list", payload: [
            "query": query,
            "filter": filter,
            "limit": 80,
            "include_thumbnail_data_url": false
        ])
    }

    func captureFrontmostApp() { try? invokeVoid("clipboard_capture_frontmost") }
    func restorePreviousApp() { try? invokeVoid("clipboard_restore_previous") }
    func copyClipboardItem(id: Int64, autoPaste: Bool = true) throws -> PasteResult {
        try invoke("clipboard_copy_item", payload: ["id": id, "auto_paste": autoPaste])
    }
    func togglePin(id: Int64) throws -> Bool { try invoke("clipboard_toggle_pin", payload: ["id": id]) }
    func deleteItem(id: Int64) throws { try invokeVoid("clipboard_delete", payload: ["id": id]) }
    func clearUnpinned() throws { try invokeVoid("clipboard_clear_unpinned") }

    func listPlugins() throws -> [TranslatorPluginView] { try invoke("list_translator_plugins") }
    func translateText(_ text: String, providerId: String?, targetLang: String) throws -> TranslateResponse {
        var payload: [String: Any] = ["text": text, "source_lang": "auto", "target_lang": targetLang]
        if let providerId { payload["provider_id"] = providerId }
        return try invoke("translate_text", payload: payload)
    }
    func translateImageFile(_ pngPath: String, providerId: String?, targetLang: String) throws -> ImageTranslateFileResult {
        var payload: [String: Any] = ["png_path": pngPath, "target_lang": targetLang]
        if let providerId { payload["provider_id"] = providerId }
        return try invoke("translate_image_file", payload: payload)
    }
    func captureSelectedText() -> String? {
        try? invoke("capture_selected_text")
    }
}
