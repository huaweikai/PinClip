#if DEBUG
import Foundation

/// Debug-only isolated data directory and one-time configuration seeding so Debug and Release
/// instances can run side-by-side without Carbon hotkey or plugin-state collisions.
enum DebugBootstrap {
    static func resolveDataDir() -> String {
        let bundleId = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = (bundleId?.isEmpty == false && bundleId != "com.pinclip.app")
            ? bundleId!
            : "com.pinclip.app.debug"
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent(folderName, isDirectory: true).path
    }

    static func prepareDataDir() -> String {
        let dataDir = resolveDataDir()
        seedShortcutsIfNeeded(dataDir: dataDir)
        seedPluginsFromReleaseIfNeeded(dataDir: dataDir)
        return dataDir
    }

    /// Seeds non-conflicting default hotkeys (⌃⌥V / ⌃⌥A / ⌃⌥T / ⌃⌥P) on first Debug launch.
    static func seedShortcutsIfNeeded(dataDir: String) {
        let dirURL = URL(fileURLWithPath: dataDir, isDirectory: true)
        let shortcutsURL = dirURL.appendingPathComponent("shortcuts.json")
        guard !FileManager.default.fileExists(atPath: shortcutsURL.path) else { return }
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let defaultDebugJson = """
        {
          "clipboard": "Ctrl+Alt+V",
          "screenshot": "Ctrl+Alt+A",
          "translate": "Ctrl+Alt+T",
          "pin_clipboard": "Ctrl+Alt+P"
        }
        """
        try? defaultDebugJson.write(to: shortcutsURL, atomically: true, encoding: .utf8)
    }

    /// One-time copy of translator plugin configs (`plugin_state.json` + `plugins/*.json`)
    /// from the Release data dir into the isolated Debug data dir before Debug has saved
    /// plugin state, so API keys work out of the box without mutating Release state.
    static func seedPluginsFromReleaseIfNeeded(dataDir: String) {
        let fm = FileManager.default
        let debugDir = URL(fileURLWithPath: dataDir, isDirectory: true)
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? debugDir.deletingLastPathComponent()
        let releaseDir = appSupport.appendingPathComponent("com.pinclip.app", isDirectory: true)
        guard releaseDir.standardizedFileURL != debugDir.standardizedFileURL else { return }

        let releaseState = releaseDir.appendingPathComponent("plugin_state.json")
        guard fm.fileExists(atPath: releaseState.path) else { return }

        let debugState = debugDir.appendingPathComponent("plugin_state.json")
        guard !fm.fileExists(atPath: debugState.path) else { return }
        try? fm.createDirectory(at: debugDir, withIntermediateDirectories: true)

        let releasePluginsDir = releaseDir.appendingPathComponent("plugins", isDirectory: true)
        let debugPluginsDir = debugDir.appendingPathComponent("plugins", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: releasePluginsDir, includingPropertiesForKeys: nil) {
            try? fm.createDirectory(at: debugPluginsDir, withIntermediateDirectories: true)
            for src in entries where src.pathExtension.lowercased() == "json" {
                let dst = debugPluginsDir.appendingPathComponent(src.lastPathComponent)
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }

        // Copy plugin_state.json (preserve 0600 permissions)
        try? fm.copyItem(at: releaseState, to: debugState)
    }
}
#endif
