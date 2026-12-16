import AppKit
import Foundation
import ServiceManagement

final class SettingsViewModel: ObservableObject {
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
    @Published private(set) var plugins: [TranslatorPluginView] = []
    @Published private(set) var permissions = SystemPermissionsStatus(
        platform: "macos",
        accessibility: false,
        screen_recording: false
    )
    @Published var statusBanner: String?
    @Published var errorBanner: String?

    private let client: PinClipClient
    private var suppressSync = false

    init(client: PinClipClient) {
        self.client = client
        loadAll()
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
        plugins = (try? client.listPlugins()) ?? []
        permissions = (try? client.getPermissions()) ?? permissions
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func updateLanguage(_ value: String) {
        guard !suppressSync else { return }
        do {
            _ = try client.setLanguage(value)
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func updateTheme(_ value: String) {
        guard !suppressSync else { return }
        do {
            _ = try client.setTheme(value)
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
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
            errorBanner = error.localizedDescription
        }
    }

    func checkPermissions(prompt: Bool) {
        permissions = (try? client.getPermissions(promptAccessibility: prompt, promptScreen: prompt)) ?? permissions
    }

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
            statusBanner = "已保存剪贴板策略"
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func clearUnpinnedClipboard() {
        do {
            try client.clearUnpinned()
            statusBanner = "已清空所有未置顶剪贴板记录"
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func saveShortcuts() {
        do {
            shortcuts = try client.saveShortcuts(shortcuts)
            statusBanner = "快捷键已保存并生效"
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func resetShortcuts() {
        do {
            shortcuts = try client.resetShortcuts()
            statusBanner = "已恢复默认快捷键"
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func togglePlugin(_ plugin: TranslatorPluginView) {
        do {
            plugins = try client.setPluginEnabled(id: plugin.id, enabled: !plugin.enabled)
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func setDefaultPlugin(_ plugin: TranslatorPluginView) {
        do {
            plugins = try client.setPluginDefault(id: plugin.id)
            errorBanner = nil
        } catch {
            errorBanner = error.localizedDescription
        }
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
