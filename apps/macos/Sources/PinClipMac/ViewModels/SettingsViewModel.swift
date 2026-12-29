import AppKit
import Carbon
import Foundation
import ServiceManagement
import UniformTypeIdentifiers

enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case clipboard
    case shortcuts
    case plugins
    case history
    case backup
    case about

    var id: String { rawValue }
}

enum ShortcutField: String, CaseIterable, Identifiable {
    case clipboard
    case translate
    case screenshot
    case pinClipboard

    var id: String { rawValue }
}

struct SettingsQuickActions {
    let openClipboard: () -> Void
    let openTranslate: () -> Void
    let openTranslateWithText: (String) -> Void
    let startScreenshotTranslate: () -> Void
    let startScreenshotPin: () -> Void
    let suspendHotKeys: () -> Void
    let resumeHotKeys: () -> Void
}

final class SettingsViewModel: ObservableObject {
    @Published var selectedSection: SettingsSection = .general {
        didSet {
            if selectedSection != .shortcuts {
                stopRecordingShortcut()
            }
            if selectedSection == .clipboard, selectedSection != oldValue {
                refreshKnownApps()
            }
            if selectedSection == .history, selectedSection != oldValue {
                loadTranslateHistory()
            }
            if selectedSection == .backup, selectedSection != oldValue {
                loadBackupConfig()
            }
        }
    }

    @Published var language: String = "auto"
    @Published var theme: String = "auto"
    @Published var motionLevel: String = "full"
    @Published var pinFocusGlow: Bool = true
    @Published var privacyRedactAvatars: Bool = true
    @Published var launchAtLogin: Bool = false
    @Published var ignoreConcealed: Bool = true
    @Published var ignoreSecrets: Bool = false
    @Published var indexImageOcr: Bool = false
    @Published var ignoredApps: [String] = []
    @Published var ignoredAppDraft: String = ""
    @Published private(set) var knownApps: [KnownAppItem] = []
    @Published var maxItems: Int = 500
    @Published var retentionDays: Int = 30
    @Published var shortcuts = ShortcutConfig(
        clipboard: "Alt+V",
        screenshot: "Alt+A",
        translate: "Alt+T",
        pin_clipboard: "Alt+P"
    )

    @Published private(set) var recordingField: ShortcutField?
    @Published private(set) var lastCapturedField: ShortcutField?
    @Published private(set) var capturePopCounter: Int = 0
    @Published private(set) var conflictField: ShortcutField?
    @Published private(set) var conflictShakeCounter: Int = 0
    @Published private(set) var plugins: [TranslatorPluginView] = []
    @Published var expandedPluginId: String?
    @Published var pluginConfigDrafts: [String: [String: String]] = [:]
    @Published private(set) var testingPluginId: String?
    @Published private(set) var pluginDebugLogEnabled: Bool = false
    @Published private(set) var pluginDebugLogs: [PluginDebugLogEntry] = []
    @Published var customPluginJson: String = PluginTemplates.presets.first?.specJson ?? ""
    @Published private(set) var glossaryEntries: [GlossaryEntry] = []
    @Published var glossarySourceDraft: String = ""
    @Published var glossaryTargetDraft: String = ""
    @Published private(set) var translateHistory: [TranslateHistoryItem] = []
    @Published private(set) var hasAnyTranslateHistory: Bool = false
    @Published var historyFilter: String = "all" {
        didSet {
            guard selectedSection == .history, historyFilter != oldValue else { return }
            loadTranslateHistory()
        }
    }
    @Published var historyQuery: String = "" {
        didSet {
            guard selectedSection == .history else { return }
            scheduleHistoryReload()
        }
    }
    private var lastHistoryQuery: String = ""
    private var historyReloadWorkItem: DispatchWorkItem?

    // Backup form state (WebDAV / iCloud Drive)
    @Published var backupProvider: String = "webdav"
    @Published private(set) var icloudStatus: IcloudBackupStatus?
    @Published var backupUrl: String = ""
    @Published var backupUsername: String = ""
    @Published var backupPassword: String = ""
    @Published var backupRemoteDir: String = "PinClip"
    @Published var backupIncludeImages: Bool = false
    @Published var backupPassphrase: String = ""
    @Published var backupAutoEnabled: Bool = false
    @Published var backupAutoIntervalMinutes: Int = 1440
    @Published var backupVersionCount: Int = 5
    @Published var backupSavePassphrase: Bool = false
    @Published private(set) var backupState: BackupStateSnapshot?
    @Published var backupVersionPickerOpen: Bool = false
    @Published private(set) var backupVersions: [BackupVersion] = []
    @Published private(set) var backupVersionsBusy: Bool = false
    @Published private(set) var backupVersionError: String?
    @Published private(set) var backupBusy: Bool = false
    @Published private(set) var backupStatus: String?

    @Published private(set) var packs: [PackStatus] = []
    @Published private(set) var packsBusy: Bool = false
    @Published private(set) var permissions = SystemPermissionsStatus(
        platform: "macos",
        accessibility: false,
        screen_recording: false
    )
    @Published var statusBanner: String?
    @Published var errorBanner: String?

    private let client: PinClipClient
    private let locale: ThemeLocaleService
    let actions: SettingsQuickActions
    private var suppressSync = false
    private var recordMonitor: Any?
    private var bannerClearWorkItem: DispatchWorkItem?

    init(client: PinClipClient, locale: ThemeLocaleService, actions: SettingsQuickActions) {
        self.client = client
        self.locale = locale
        self.actions = actions
        loadAll()
    }

    deinit {
        bannerClearWorkItem?.cancel()
        stopRecordingShortcut()
    }

    func loadAll() {
        suppressSync = true
        defer { suppressSync = false }

        if let snapshot = try? client.getAppSettings() {
            language = snapshot.language
            theme = snapshot.theme
            motionLevel = snapshot.resolvedMotionLevel
            pinFocusGlow = snapshot.resolvedPinFocusGlow
            privacyRedactAvatars = snapshot.resolvedPrivacyRedactAvatars
            ignoreConcealed = snapshot.clipboard.ignore_concealed
            ignoreSecrets = snapshot.clipboard.ignore_secrets
            indexImageOcr = snapshot.clipboard.index_image_ocr
            ignoredApps = snapshot.clipboard.ignored_apps
            maxItems = Int(snapshot.clipboard.max_items)
            retentionDays = Int(snapshot.clipboard.retention_days)
        }
        refreshKnownApps()
        if let sc = try? client.getShortcuts() {
            shortcuts = sc
        }
        syncPlugins((try? client.listPlugins()) ?? [])
        glossaryEntries = (try? client.listGlossary()) ?? []
        refreshPluginDebugLogs()
        permissions = (try? client.getPermissions()) ?? permissions
        refreshPacks()
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        if selectedSection == .backup {
            loadBackupConfig()
        }
    }

    private func syncPlugins(_ list: [TranslatorPluginView]) {
        if plugins != list {
            plugins = list
        }
        var nextDrafts = pluginConfigDrafts
        for plugin in list {
            var draft = nextDrafts[plugin.id] ?? [:]
            for field in plugin.config_schema {
                if let saved = plugin.config[field.key] {
                    draft[field.key] = saved
                } else if draft[field.key] == nil, let defVal = field.default_value {
                    draft[field.key] = defVal
                }
            }
            nextDrafts[plugin.id] = draft
        }
        if nextDrafts != pluginConfigDrafts {
            pluginConfigDrafts = nextDrafts
        }
    }

    private func showSuccess(_ msg: String) {
        bannerClearWorkItem?.cancel()
        errorBanner = nil
        statusBanner = msg
        scheduleBannerClear()
    }

    private func showError(_ msg: String) {
        bannerClearWorkItem?.cancel()
        statusBanner = nil
        errorBanner = msg
        scheduleBannerClear(delay: 3.5)
    }

    private func scheduleBannerClear(delay: TimeInterval = 2.4) {
        let work = DispatchWorkItem { [weak self] in
            self?.statusBanner = nil
            self?.errorBanner = nil
        }
        bannerClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - General

    func updateLanguage(_ value: String) {
        guard !suppressSync else { return }
        do {
            _ = try client.setLanguage(value)
            showSuccess(locale.str(L10n.Settings.statusLanguageUpdated))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func updateTheme(_ value: String) {
        guard !suppressSync else { return }
        do {
            _ = try client.setTheme(value)
            showSuccess(locale.str(L10n.Settings.statusThemeUpdated))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func updateMotionLevel(_ value: String) {
        guard !suppressSync else { return }
        do {
            let saved = try client.setMotionLevel(value)
            motionLevel = saved
            locale.applyMotionLevel(saved)
            showSuccess(locale.str(L10n.Settings.statusMotionUpdated))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func updatePinFocusGlow(_ enabled: Bool) {
        guard !suppressSync else { return }
        do {
            let saved = try client.setPinFocusGlow(enabled)
            pinFocusGlow = saved
            locale.applyPinFocusGlow(saved)
            showSuccess(locale.str(L10n.Settings.statusPinGlowUpdated))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func updatePrivacyRedactAvatars(_ enabled: Bool) {
        guard !suppressSync else { return }
        do {
            let saved = try client.setPrivacyRedactAvatars(enabled)
            privacyRedactAvatars = saved
            locale.applyPrivacyRedactAvatars(saved)
            showSuccess(locale.str(L10n.Settings.statusPrivacyAvatarsUpdated))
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

    func refreshKnownApps() {
        knownApps = (try? client.listKnownClipboardApps()) ?? []
    }

    func addIgnoredAppFromDraft() {
        let trimmed = ignoredAppDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !ignoredApps.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            ignoredApps.append(trimmed)
        }
        ignoredAppDraft = ""
    }

    func removeIgnoredApp(_ entry: String) {
        ignoredApps.removeAll { $0.caseInsensitiveCompare(entry) == .orderedSame }
    }

    func isKnownAppIgnored(_ app: KnownAppItem) -> Bool {
        ignoredApps.contains { rule in
            rule.caseInsensitiveCompare(app.id) == .orderedSame
                || rule.caseInsensitiveCompare(app.name) == .orderedSame
        }
    }

    func toggleKnownAppIgnored(_ app: KnownAppItem) {
        if isKnownAppIgnored(app) {
            ignoredApps.removeAll { rule in
                rule.caseInsensitiveCompare(app.id) == .orderedSame
                    || rule.caseInsensitiveCompare(app.name) == .orderedSame
            }
        } else {
            let value = app.id.isEmpty ? app.name : app.id
            if !value.isEmpty {
                ignoredApps.append(value)
            }
        }
    }

    func displayLabel(forIgnoredApp rule: String) -> String {
        if let match = knownApps.first(where: { $0.id.caseInsensitiveCompare(rule) == .orderedSame }),
           !match.name.isEmpty,
           match.name.caseInsensitiveCompare(rule) != .orderedSame {
            return "\(match.name) (\(rule))"
        }
        return rule
    }

    func saveClipboardPolicy() {
        if !ignoredAppDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            addIgnoredAppFromDraft()
        }
        do {
            let saved = try client.saveClipboardSettings(ClipboardSettings(
                ignore_concealed: ignoreConcealed,
                ignore_secrets: ignoreSecrets,
                ignored_apps: ignoredApps,
                index_image_ocr: indexImageOcr,
                max_items: UInt32(max(0, maxItems)),
                retention_days: UInt32(max(0, retentionDays))
            ))
            ignoreConcealed = saved.ignore_concealed
            ignoreSecrets = saved.ignore_secrets
            indexImageOcr = saved.index_image_ocr
            ignoredApps = saved.ignored_apps
            maxItems = Int(saved.max_items)
            retentionDays = Int(saved.retention_days)
            showSuccess(locale.str(L10n.Settings.statusClipboardSaved))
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
        case .screenshot: return shortcuts.screenshot
        case .pinClipboard: return shortcuts.pin_clipboard
        }
    }

    func setShortcutValue(_ value: String, for field: ShortcutField) {
        switch field {
        case .clipboard: shortcuts.clipboard = value
        case .translate: shortcuts.translate = value
        case .screenshot: shortcuts.screenshot = value
        case .pinClipboard: shortcuts.pin_clipboard = value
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
                if self.hasConflict(recorded, excluding: activeField) {
                    self.conflictField = activeField
                    self.conflictShakeCounter &+= 1
                    self.stopRecordingShortcut()
                    self.showError(self.locale.str(L10n.Settings.scConflict))
                    return nil
                }
                self.conflictField = nil
                self.setShortcutValue(recorded, for: activeField)
                self.lastCapturedField = activeField
                self.capturePopCounter &+= 1
                PinMotion.haptic(.alignment)
                self.stopRecordingShortcut()
                self.showSuccess("\(HotKeyManager.formatDisplay(recorded)) · \(self.locale.str(L10n.Settings.scSave))")
                return nil
            }
            return nil
        }
    }

    private func hasConflict(_ candidate: String, excluding field: ShortcutField) -> Bool {
        let normalized = candidate.lowercased()
        for other in ShortcutField.allCases where other != field {
            if shortcutValue(for: other).lowercased() == normalized {
                return true
            }
        }
        return false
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
        for field in ShortcutField.allCases {
            if hasConflict(shortcutValue(for: field), excluding: field) {
                conflictField = field
                conflictShakeCounter &+= 1
                showError(locale.str(L10n.Settings.scConflict))
                return
            }
        }
        conflictField = nil
        do {
            shortcuts = try client.saveShortcuts(shortcuts)
            showSuccess(locale.str(L10n.Settings.statusShortcutsSaved))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func resetShortcuts() {
        stopRecordingShortcut()
        conflictField = nil
        do {
            shortcuts = try client.resetShortcuts()
            showSuccess(locale.str(L10n.Settings.statusShortcutsReset))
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

    func editCustomPluginJson(_ plugin: TranslatorPluginView, notice: String) {
        guard let specJson = plugin.custom_spec_json, !specJson.isEmpty else { return }
        customPluginJson = specJson
        showSuccess(notice)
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

    func refreshPluginDebugLogs() {
        if let state = try? client.getPluginDebugLogState() {
            pluginDebugLogEnabled = state.enabled
            pluginDebugLogs = state.logs
        }
    }

    func togglePluginDebugLogging() {
        do {
            let state = try client.setPluginDebugLogging(enabled: !pluginDebugLogEnabled)
            pluginDebugLogEnabled = state.enabled
            pluginDebugLogs = state.logs
        } catch {
            showError(error.localizedDescription)
        }
    }

    func clearPluginDebugLogs() {
        do {
            let state = try client.clearPluginDebugLogs()
            pluginDebugLogEnabled = state.enabled
            pluginDebugLogs = state.logs
        } catch {
            showError(error.localizedDescription)
        }
    }

    var formattedPluginDebugLogText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return pluginDebugLogs.map { entry in
            let ts = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(entry.timestamp_ms) / 1000.0))
            let statusStr = entry.status.map(String.init) ?? "ERR"
            var lines: [String] = [
                "[\(ts)] [\(entry.stage)] \(entry.plugin_id) \(entry.method) \(entry.url)",
                "  Status: \(statusStr) (\(entry.duration_ms)ms)"
            ]
            if !entry.headers.isEmpty {
                let hdr = entry.headers
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key): \($0.value)" }
                    .joined(separator: " | ")
                lines.append("  Headers: \(hdr)")
            }
            if let body = entry.request_body, !body.isEmpty {
                lines.append("  Request: \(body)")
            }
            if let resp = entry.response_body, !resp.isEmpty {
                lines.append("  Response: \(resp)")
            }
            if let err = entry.error, !err.isEmpty {
                lines.append("  Error: \(err)")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    func copyPluginDebugLogs() {
        let text = formattedPluginDebugLogText
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showSuccess(locale.str(L10n.Settings.pluginDebugLogCopied))
    }

    func addGlossaryEntry() {
        let src = glossarySourceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return }
        let tgt = glossaryTargetDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = glossaryEntries.filter {
            $0.source.caseInsensitiveCompare(src) != .orderedSame
        }
        next.insert(GlossaryEntry(source: src, target: tgt), at: 0)
        do {
            glossaryEntries = try client.saveGlossary(next)
            glossarySourceDraft = ""
            glossaryTargetDraft = ""
            showSuccess(locale.str(L10n.Settings.glossarySaved))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func removeGlossaryEntry(_ entry: GlossaryEntry) {
        let next = glossaryEntries.filter { $0.source != entry.source }
        do {
            glossaryEntries = try client.saveGlossary(next)
            showSuccess(locale.str(L10n.Settings.glossarySaved))
        } catch {
            showError(error.localizedDescription)
        }
    }

    // MARK: - Translation History

    func loadTranslateHistory() {
        historyReloadWorkItem?.cancel()
        let query = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let starredOnly = historyFilter == "starred"
        lastHistoryQuery = query
        do {
            translateHistory = try client.listTranslateHistory(
                limit: starredOnly ? 1000 : 200,
                query: query.isEmpty ? nil : query,
                starredOnly: starredOnly
            )
            if query.isEmpty && !starredOnly {
                hasAnyTranslateHistory = !translateHistory.isEmpty
            } else {
                hasAnyTranslateHistory = !((try? client.listTranslateHistory(limit: 1)) ?? []).isEmpty
            }
        } catch {
            translateHistory = []
            hasAnyTranslateHistory = false
            showError(error.localizedDescription)
        }
    }

    private func scheduleHistoryReload() {
        let trimmed = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != lastHistoryQuery else { return }
        historyReloadWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.loadTranslateHistory()
        }
        historyReloadWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Called from the core `translate:history-changed` event so the open History section refreshes live.
    func handleHistoryChanged() {
        if selectedSection == .history {
            loadTranslateHistory()
        }
    }

    func copyHistoryText(_ text: String, translated: Bool) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showSuccess(locale.str(translated ? L10n.Settings.historyCopiedTrans : L10n.Settings.historyCopiedOrig))
    }

    func openHistoryInTranslate(_ item: TranslateHistoryItem) {
        actions.openTranslateWithText(item.source_text)
    }

    func toggleHistoryStar(_ item: TranslateHistoryItem) {
        do {
            let nowStarred = try client.toggleTranslateHistoryStar(id: item.id)
            loadTranslateHistory()
            showSuccess(locale.str(nowStarred ? L10n.Translate.starredToast : L10n.Translate.unstarredToast))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func exportTranslateHistory(format: String) {
        let starredOnly = historyFilter == "starred"
        do {
            let items = try client.listTranslateHistory(limit: 1, starredOnly: starredOnly)
            if items.isEmpty {
                showError(locale.str(L10n.Settings.historyExportEmpty))
                return
            }
            let content = try client.exportTranslateHistory(format: format, starredOnly: starredOnly)
            let isCsv = format.lowercased() == "csv"
            let ext = isCsv ? "csv" : "md"
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = starredOnly ? "PinClip_Vocabulary.\(ext)" : "PinClip_Translate_History.\(ext)"
            if let ut = UTType(filenameExtension: ext) {
                panel.allowedContentTypes = [ut]
            }
            if panel.runModal() == .OK, let url = panel.url {
                try content.write(to: url, atomically: true, encoding: .utf8)
                showSuccess("\(locale.str(L10n.Settings.historyExported)): \(url.lastPathComponent)")
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    func deleteTranslateHistoryItem(_ item: TranslateHistoryItem) {
        do {
            try client.deleteTranslateHistoryItem(id: item.id)
            translateHistory.removeAll { $0.id == item.id }
            showSuccess(locale.str(L10n.Settings.historyDeleted))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func clearTranslateHistory() {
        do {
            try client.clearTranslateHistory(keepStarred: true)
            if !historyQuery.isEmpty { historyQuery = "" }
            loadTranslateHistory()
            showSuccess(locale.str(L10n.Settings.historyCleared))
        } catch {
            showError(error.localizedDescription)
        }
    }

    // MARK: - Backup (WebDAV / iCloud Drive)

    func loadBackupConfig() {
        guard let cfg = try? client.getBackupConfig() else { return }
        backupProvider = cfg.provider
        backupUrl = cfg.url
        backupUsername = cfg.username
        backupPassword = cfg.password
        backupRemoteDir = cfg.remote_dir
        backupIncludeImages = cfg.include_images
        backupAutoEnabled = cfg.auto_enabled
        backupAutoIntervalMinutes = cfg.auto_interval_minutes
        backupVersionCount = cfg.version_count
        backupSavePassphrase = cfg.save_passphrase
        backupPassphrase = ""
        refreshIcloudStatus()
        refreshBackupState()
    }

    func refreshIcloudStatus() {
        icloudStatus = try? client.getIcloudBackupStatus()
    }

    func refreshBackupState() {
        backupState = try? client.getBackupState()
    }

    var backupHasSavedPassphrase: Bool {
        backupSavePassphrase && (backupState?.has_saved_passphrase ?? false)
    }

    var backupStatusLine: String {
        guard let state = backupState, let ms = state.last_success_at_ms else {
            return locale.str(L10n.Settings.backupNeverBackedUp)
        }
        var line = locale.str(L10n.Settings.backupLastSuccessPrefix) + Self.formatBackupTimestamp(ms)
        if let err = state.last_error, !err.isEmpty {
            line += "\n" + locale.str(L10n.Settings.backupLastErrorPrefix) + err
        }
        return line
    }

    static func formatBackupTimestamp(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Switches provider and persists immediately so the choice survives tab
    /// switches and relaunches.
    func selectBackupProvider(_ provider: String) {
        backupProvider = provider
        if provider == "icloud" {
            refreshIcloudStatus()
        }
        persistBackupPreferences()
    }

    func setBackupAutoEnabled(_ enabled: Bool) {
        backupAutoEnabled = enabled
        persistBackupPreferences()
    }

    func setBackupAutoInterval(_ minutes: Int) {
        backupAutoIntervalMinutes = minutes
        persistBackupPreferences()
    }

    func setBackupVersionCount(_ count: Int) {
        backupVersionCount = count
        persistBackupPreferences()
    }

    func setBackupSavePassphrase(_ enabled: Bool) {
        backupSavePassphrase = enabled
        persistBackupPreferences()
    }

    private func persistBackupPreferences() {
        do {
            _ = try persistBackupConfig()
        } catch {
            let msg = locale.str(L10n.Settings.backupErrorPrefix) + error.localizedDescription
            backupStatus = msg
            showError(msg)
        }
    }

    @discardableResult
    private func persistBackupConfig() throws -> BackupConfig {
        let cfg = BackupConfig(
            provider: backupProvider,
            url: backupUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            username: backupUsername.trimmingCharacters(in: .whitespacesAndNewlines),
            password: backupPassword,
            remote_dir: backupRemoteDir.trimmingCharacters(in: .whitespacesAndNewlines),
            include_images: backupIncludeImages,
            save_passphrase: backupSavePassphrase,
            auto_enabled: backupAutoEnabled,
            auto_interval_minutes: backupAutoIntervalMinutes,
            version_count: backupVersionCount
        )
        let pass = backupPassphrase.isEmpty ? nil : backupPassphrase
        let saved = try client.saveBackupConfig(cfg, passphrase: pass)
        if saved.save_passphrase && pass != nil {
            // Secret is now in OS secure storage; clear the field so the UI shows the saved state.
            backupPassphrase = ""
        }
        backupProvider = saved.provider
        backupUrl = saved.url
        backupRemoteDir = saved.remote_dir
        backupAutoEnabled = saved.auto_enabled
        backupAutoIntervalMinutes = saved.auto_interval_minutes
        backupVersionCount = saved.version_count
        backupSavePassphrase = saved.save_passphrase
        refreshBackupState()
        return saved
    }

    private func validateBackupConfig(_ saved: BackupConfig) -> Bool {
        if saved.provider == "icloud" {
            refreshIcloudStatus()
            if icloudStatus?.available != true {
                let msg = locale.str(L10n.Settings.backupErrorIcloudUnavailable)
                backupStatus = msg
                showError(msg)
                return false
            }
            return true
        }
        if saved.url.isEmpty {
            let msg = locale.str(L10n.Settings.backupErrorNoUrl)
            backupStatus = msg
            showError(msg)
            return false
        }
        return true
    }

    func runBackup() {
        guard !backupBusy else { return }
        let pass = backupPassphrase.isEmpty ? nil : backupPassphrase
        let saved: BackupConfig
        do {
            saved = try persistBackupConfig()
        } catch {
            let msg = locale.str(L10n.Settings.backupErrorPrefix) + error.localizedDescription
            backupStatus = msg
            showError(msg)
            return
        }
        guard validateBackupConfig(saved) else { return }
        backupBusy = true
        backupStatus = locale.str(L10n.Settings.backupStatusRunning)
        let clientRef = client
        let doneText = locale.str(L10n.Settings.backupStatusDone)
        let encText = locale.str(L10n.Settings.backupEncryptedBadge)
        let errPrefix = locale.str(L10n.Settings.backupErrorPrefix)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: Result<BackupRunResult, Error>
            do {
                outcome = .success(try clientRef.runBackup(passphrase: pass))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.backupBusy = false
                switch outcome {
                case .success(let res):
                    var msg = "\(doneText) · \(Self.formatBackupBytes(res.bytes))"
                    if res.encrypted { msg += " · \(encText)" }
                    self.backupStatus = msg
                    self.showSuccess(msg)
                    self.refreshBackupState()
                case .failure(let error):
                    let msg = errPrefix + error.localizedDescription
                    self.backupStatus = msg
                    self.showError(msg)
                }
            }
        }
    }

    func openRestoreVersionPicker() {
        guard !backupBusy else { return }
        let saved: BackupConfig
        do {
            saved = try persistBackupConfig()
        } catch {
            let msg = locale.str(L10n.Settings.backupRestoreErrorPrefix) + error.localizedDescription
            backupStatus = msg
            showError(msg)
            return
        }
        guard validateBackupConfig(saved) else { return }
        backupVersionError = nil
        backupVersions = []
        backupVersionsBusy = true
        backupVersionPickerOpen = true
        let clientRef = client
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: Result<[BackupVersion], Error>
            do {
                outcome = .success(try clientRef.listBackupVersions())
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.backupVersionsBusy = false
                switch outcome {
                case .success(let versions):
                    self.backupVersions = versions
                case .failure(let error):
                    self.backupVersionError = error.localizedDescription
                }
            }
        }
    }

    func restoreBackup(version: String? = nil) {
        guard !backupBusy else { return }
        let pass = backupPassphrase.isEmpty ? nil : backupPassphrase
        let saved: BackupConfig
        do {
            saved = try persistBackupConfig()
        } catch {
            let msg = locale.str(L10n.Settings.backupRestoreErrorPrefix) + error.localizedDescription
            backupStatus = msg
            showError(msg)
            return
        }
        guard validateBackupConfig(saved) else { return }
        backupBusy = true
        backupStatus = locale.str(L10n.Settings.backupStatusRestoring)
        let clientRef = client
        let doneText = locale.str(L10n.Settings.backupStatusRestoreDone)
        let errPrefix = locale.str(L10n.Settings.backupRestoreErrorPrefix)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: Result<BackupRestoreResult, Error>
            do {
                outcome = .success(try clientRef.restoreBackup(passphrase: pass, version: version))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.backupBusy = false
                switch outcome {
                case .success:
                    self.backupStatus = doneText
                    self.showSuccess(doneText)
                    self.loadAll()
                    self.refreshBackupState()
                case .failure(let error):
                    let msg = errPrefix + error.localizedDescription
                    self.backupStatus = msg
                    self.showError(msg)
                    self.refreshBackupState()
                }
            }
        }
    }

    private static func formatBackupBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.2f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }

    // MARK: - Capability Packs

    func refreshPacks() {
        do {
            packs = try client.listPacks()
        } catch {
            showError(error.localizedDescription)
        }
    }

    func choosePackToImport(expectedId: String? = nil) {
        guard !packsBusy else { return }
        let panel = NSOpenPanel()
        panel.title = locale.str(L10n.Settings.packsImport)
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        installPack(zipPath: url.path, expectedId: expectedId)
    }

    private func installPack(zipPath: String, expectedId: String?) {
        guard !packsBusy else { return }
        packsBusy = true
        let client = self.client
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<PackInstallResult, Error>
            do {
                outcome = .success(try client.installPack(zipPath: zipPath, expectedId: expectedId))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.packsBusy = false
                switch outcome {
                case .success(let result):
                    self.packs = result.packs
                    self.showSuccess(self.locale.str(L10n.Settings.packsImported))
                case .failure(let error):
                    self.showError(self.locale.str(L10n.Settings.packsImportFailedPrefix) + error.localizedDescription)
                    self.refreshPacks()
                }
            }
        }
    }

    func removePack(id: String) {
        guard !packsBusy else { return }
        packsBusy = true
        let client = self.client
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<[PackStatus], Error>
            do {
                outcome = .success(try client.removePack(id: id))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.packsBusy = false
                switch outcome {
                case .success(let updated):
                    self.packs = updated
                    self.showSuccess(self.locale.str(L10n.Settings.packsRemoved))
                case .failure(let error):
                    self.showError(error.localizedDescription)
                    self.refreshPacks()
                }
            }
        }
    }

    func openPackReleases() {
        if let url = URL(string: "\(AppInfo.repoUrl)/releases") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - About & Version

    var resolvedVersion: String {
        if let bundled = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !bundled.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return bundled.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return AppInfo.version
    }

    var displayVersion: String {
        "v\(resolvedVersion)"
    }

    var runtimePlatformSummary: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        return "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) (\(arch))"
    }

    func copyVersionInfo() {
        let info = "PinClip \(displayVersion) · \(runtimePlatformSummary)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info, forType: .string)
        PinMotion.haptic(.generic)
        showSuccess(locale.str(L10n.About.versionCopied))
    }

    func openRepository() {
        if let url = URL(string: AppInfo.repoUrl) {
            NSWorkspace.shared.open(url)
        }
    }
}
