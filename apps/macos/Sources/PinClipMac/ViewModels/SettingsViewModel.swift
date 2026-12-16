import AppKit
import Carbon
import Foundation
import ServiceManagement

enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case clipboard
    case shortcuts
    case plugins

    var id: String { rawValue }
}

enum ShortcutField: String, CaseIterable, Identifiable {
    case clipboard
    case translate
    case screenshotTranslate
    case screenshot

    var id: String { rawValue }
}

struct SettingsQuickActions {
    let openClipboard: () -> Void
    let openTranslate: () -> Void
    let startScreenshotTranslate: () -> Void
    let startScreenshotPin: () -> Void
    let suspendHotKeys: () -> Void
    let resumeHotKeys: () -> Void
}

final class SettingsViewModel: ObservableObject {
    @Published var selectedSection: SettingsSection = .general

    @Published var language: String = "auto"
    @Published var theme: String = "auto"
    @Published var launchAtLogin: Bool = false
    @Published var ignoreConcealed: Bool = true
    @Published var maxItems: Int = 500
    @Published var retentionDays: Int = 30
    @Published var shortcuts = ShortcutConfig(
        clipboard: "Alt+V",
        screenshot: "Alt+A",
        translate: "Alt+T",
        screenshot_translate: "Alt+S"
    )

    @Published private(set) var recordingField: ShortcutField?
    @Published private(set) var plugins: [TranslatorPluginView] = []
    @Published var expandedPluginId: String?
    @Published var pluginConfigDrafts: [String: [String: String]] = [:]
    @Published private(set) var testingPluginId: String?
    @Published var customPluginJson: String = PluginTemplates.presets.first?.specJson ?? ""

    @Published private(set) var permissions = SystemPermissionsStatus(
        platform: "macos",
        accessibility: false,
        screen_recording: false
    )
    @Published var statusBanner: String?
    @Published var errorBanner: String?

    private let client: PinClipClient
    let actions: SettingsQuickActions
    private var suppressSync = false
    private var recordMonitor: Any?

    init(client: PinClipClient, actions: SettingsQuickActions) {
        self.client = client
        self.actions = actions
        loadAll()
    }

    deinit {
        stopRecordingShortcut()
    }

    func loadAll() {
        suppressSync = true
        defer { suppressSync = false }

        if let snapshot = try? client.getAppSettings() {
            language = snapshot.language
            theme = snapshot.theme
            ignoreConcealed = snapshot.clipboard.ignore_concealed
            maxItems = Int(snapshot.clipboard.max_items)
            retentionDays = Int(snapshot.clipboard.retention_days)
        }
        if let sc = try? client.getShortcuts() {
            shortcuts = sc
        }
        syncPlugins((try? client.listPlugins()) ?? [])
        permissions = (try? client.getPermissions()) ?? permissions
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    private func syncPlugins(_ list: [TranslatorPluginView]) {
        plugins = list
        for plugin in list {
            var draft = pluginConfigDrafts[plugin.id] ?? [:]
            for field in plugin.config_schema {
                if let saved = plugin.config[field.key] {
                    draft[field.key] = saved
                } else if draft[field.key] == nil, let defVal = field.default_value {
                    draft[field.key] = defVal
                }
            }
            pluginConfigDrafts[plugin.id] = draft
        }
    }

    private func showSuccess(_ msg: String) {
        errorBanner = nil
        statusBanner = msg
    }

    private func showError(_ msg: String) {
        statusBanner = nil
        errorBanner = msg
    }

    // MARK: - General

    func updateLanguage(_ value: String) {
        guard !suppressSync else { return }
        do {
            _ = try client.setLanguage(value)
            errorBanner = nil
        } catch {
            showError(error.localizedDescription)
        }
    }

    func updateTheme(_ value: String) {
        guard !suppressSync else { return }
        do {
            _ = try client.setTheme(value)
            errorBanner = nil
        } catch {
            showError(error.localizedDescription)
        }
    }

    func updateLaunchAtLogin(_ enabled: Bool) {
        guard !suppressSync else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            errorBanner = nil
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            showError(error.localizedDescription)
        }
    }

    func checkPermissions(prompt: Bool) {
        permissions = (try? client.getPermissions(promptAccessibility: prompt, promptScreen: prompt)) ?? permissions
    }

    func openAccessibilityPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openScreenRecordingPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Clipboard Policy

    func saveClipboardPolicy() {
        do {
            let saved = try client.saveClipboardSettings(ClipboardSettings(
                ignore_concealed: ignoreConcealed,
                max_items: UInt32(max(0, maxItems)),
                retention_days: UInt32(max(0, retentionDays))
            ))
            ignoreConcealed = saved.ignore_concealed
            maxItems = Int(saved.max_items)
            retentionDays = Int(saved.retention_days)
            showSuccess("剪贴板策略已保存")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func clearUnpinnedClipboard() {
        do {
            try client.clearUnpinned()
            showSuccess("已清空所有未置顶剪贴板记录")
        } catch {
            showError(error.localizedDescription)
        }
    }

    // MARK: - Shortcuts & Live Recorder

    func shortcutValue(for field: ShortcutField) -> String {
        switch field {
        case .clipboard: return shortcuts.clipboard
        case .translate: return shortcuts.translate
        case .screenshotTranslate: return shortcuts.screenshot_translate
        case .screenshot: return shortcuts.screenshot
        }
    }

    func setShortcutValue(_ value: String, for field: ShortcutField) {
        switch field {
        case .clipboard: shortcuts.clipboard = value
        case .translate: shortcuts.translate = value
        case .screenshotTranslate: shortcuts.screenshot_translate = value
        case .screenshot: shortcuts.screenshot = value
        }
    }

    func toggleRecording(for field: ShortcutField) {
        if recordingField == field {
            stopRecordingShortcut()
            return
        }
        stopRecordingShortcut()
        recordingField = field
        actions.suspendHotKeys()

        recordMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let activeField = self.recordingField else { return event }
            if Int(event.keyCode) == kVK_Escape {
                self.stopRecordingShortcut()
                return nil
            }
            if let recorded = Self.canonicalShortcut(from: event) {
                self.setShortcutValue(recorded, for: activeField)
                self.stopRecordingShortcut()
                self.showSuccess("已录制 \(HotKeyManager.formatDisplay(recorded))，点击「保存快捷键」生效")
                return nil
            }
            return nil
        }
    }

    func stopRecordingShortcut() {
        if let monitor = recordMonitor {
            NSEvent.removeMonitor(monitor)
            recordMonitor = nil
        }
        if recordingField != nil {
            recordingField = nil
            actions.resumeHotKeys()
        }
    }

    func saveShortcuts() {
        stopRecordingShortcut()
        do {
            shortcuts = try client.saveShortcuts(shortcuts)
            showSuccess("全局快捷键已保存并生效")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func resetShortcuts() {
        stopRecordingShortcut()
        do {
            shortcuts = try client.resetShortcuts()
            showSuccess("已恢复默认快捷键")
        } catch {
            showError(error.localizedDescription)
        }
    }

    private static func canonicalShortcut(from event: NSEvent) -> String? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var parts: [String] = []
        if mods.contains(.control) { parts.append("Ctrl") }
        if mods.contains(.option) { parts.append("Alt") }
        if mods.contains(.shift) { parts.append("Shift") }
        if mods.contains(.command) { parts.append("Super") }
        guard !parts.isEmpty else { return nil }

        guard let keyName = keyToken(from: Int(event.keyCode)) else { return nil }
        parts.append(keyName)
        return parts.joined(separator: "+")
    }

    private static func keyToken(from keyCode: Int) -> String? {
        let map: [Int: String] = [
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
            kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
            kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
            kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
            kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
            kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
            kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
            kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
            kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
            kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
            kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
            kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
            kVK_Space: "Space", kVK_Tab: "Tab", kVK_Return: "Enter",
            kVK_Delete: "Backspace", kVK_ForwardDelete: "Delete",
            kVK_UpArrow: "Up", kVK_DownArrow: "Down",
            kVK_LeftArrow: "Left", kVK_RightArrow: "Right",
            kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
            kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
            kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'",
            kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
            kVK_ANSI_Slash: "/", kVK_ANSI_Backslash: "\\", kVK_ANSI_Grave: "`"
        ]
        return map[keyCode]
    }

    // MARK: - Plugins

    func togglePlugin(_ plugin: TranslatorPluginView) {
        do {
            syncPlugins(try client.setPluginEnabled(id: plugin.id, enabled: !plugin.enabled))
            errorBanner = nil
        } catch {
            showError(error.localizedDescription)
        }
    }

    func setDefaultPlugin(_ plugin: TranslatorPluginView) {
        do {
            syncPlugins(try client.setPluginDefault(id: plugin.id))
            showSuccess("已设「\(plugin.name)」为默认翻译引擎")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func movePlugin(_ plugin: TranslatorPluginView, direction: String) {
        do {
            syncPlugins(try client.movePlugin(id: plugin.id, direction: direction))
            errorBanner = nil
        } catch {
            showError(error.localizedDescription)
        }
    }

    func configValue(pluginId: String, key: String) -> String {
        pluginConfigDrafts[pluginId]?[key] ?? ""
    }

    func setConfigValue(_ value: String, pluginId: String, key: String) {
        var dict = pluginConfigDrafts[pluginId] ?? [:]
        dict[key] = value
        pluginConfigDrafts[pluginId] = dict
    }

    func savePluginConfig(_ plugin: TranslatorPluginView) {
        let draft = pluginConfigDrafts[plugin.id] ?? [:]
        do {
            syncPlugins(try client.savePluginConfig(id: plugin.id, config: draft))
            showSuccess("已保存「\(plugin.name)」配置")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func testPlugin(_ plugin: TranslatorPluginView) {
        testingPluginId = plugin.id
        statusBanner = "正在测试「\(plugin.name)」..."
        errorBanner = nil
        let clientRef = client
        let pid = plugin.id
        let pname = plugin.name

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let start = Date()
            do {
                let res = try clientRef.testProvider(id: pid)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.testingPluginId == pid { self.testingPluginId = nil }
                    self.showSuccess("「\(pname)」连通成功 (\(ms)ms)：\(res.translated_text)")
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.testingPluginId == pid { self.testingPluginId = nil }
                    self.showError("「\(pname)」测试失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func installCustomPlugin() {
        let trimmed = customPluginJson.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showError("请先输入或选择插件 JSON 模板")
            return
        }
        do {
            syncPlugins(try client.installCustomPlugin(specJson: trimmed))
            showSuccess("自定义翻译插件安装 / 更新成功")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func deleteCustomPlugin(_ plugin: TranslatorPluginView) {
        do {
            syncPlugins(try client.deleteCustomPlugin(id: plugin.id))
            if expandedPluginId == plugin.id {
                expandedPluginId = nil
            }
            showSuccess("已删除插件「\(plugin.name)」")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func reloadPlugins() {
        do {
            syncPlugins(try client.reloadPlugins())
            showSuccess("已重新加载自定义插件")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func applyPresetTemplate(_ preset: PluginTemplateItem) {
        customPluginJson = preset.specJson
        showSuccess("已填入「\(preset.name)」模板")
    }

    func openDataFolder() {
        if let dir = try? client.getDataDir() {
            NSWorkspace.shared.open(URL(fileURLWithPath: dir, isDirectory: true))
        }
    }

    func openPluginsFolder() {
        if let dir = try? client.getPluginsDir() {
            NSWorkspace.shared.open(URL(fileURLWithPath: dir, isDirectory: true))
        }
    }
}
