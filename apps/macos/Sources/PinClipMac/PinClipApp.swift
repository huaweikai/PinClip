import AppKit

@main
final class PinClipAppDelegate: NSObject, NSApplicationDelegate {
    private let coordinator = AppCoordinator()

    static func main() {
        let app = NSApplication.shared
        let delegate = PinClipAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.shutdown()
    }
}
