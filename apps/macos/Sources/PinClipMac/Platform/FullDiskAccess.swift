import AppKit

enum FullDiskAccess {
    static func openSystemSettings() {
        let settings = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        if let url = URL(string: settings + "?Privacy_AllFiles"), NSWorkspace.shared.open(url) {
            return
        }
        if let url = URL(string: settings) {
            NSWorkspace.shared.open(url)
        }
    }
}
