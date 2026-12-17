import AppKit

@main
final class PinClipAppDelegate: NSObject, NSApplicationDelegate {
    private let coordinator = AppCoordinator()

    static func main() {
        // Opt out of macOS 15/26 heuristic AutoFill controller so focusing search/annotation
        // inputs does not spawn a persistent "AutoFill (PinClip)" background XPC helper process.
        UserDefaults.standard.register(defaults: [
            "NSAutoFillHeuristicControllerEnabled": false
        ])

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
