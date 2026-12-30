import Foundation

/// Owns the single periodic auto-backup timer; core decides whether a backup is due.
final class AutoBackupScheduler {
    private var timer: DispatchSourceTimer?
    private let queue: DispatchQueue

    var isRunning: Bool { timer != nil }

    init(queue: DispatchQueue = DispatchQueue(label: "com.pinclip.app.autobackup", qos: .utility)) {
        self.queue = queue
    }

    deinit {
        stop()
    }

    /// Starts (or restarts) the periodic backup timer: first check after `initialDelay`,
    /// then repeating every `interval`.
    func start(
        initialDelay: DispatchTimeInterval = .seconds(60),
        interval: DispatchTimeInterval = .seconds(30 * 60),
        leeway: DispatchTimeInterval = .seconds(30),
        tick: @escaping () -> Void
    ) {
        stop()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + initialDelay, repeating: interval, leeway: leeway)
        source.setEventHandler(handler: tick)
        source.resume()
        timer = source
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}
