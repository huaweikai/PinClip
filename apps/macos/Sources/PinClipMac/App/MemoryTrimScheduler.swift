import Darwin
import Foundation

/// Coalesces memory trim requests after heavy windows close or background copies occur,
/// and suppresses late scheduling once stopped during app shutdown.
final class MemoryTrimScheduler {
    private var workItem: DispatchWorkItem?
    private var isStopped = false
    private let queue: DispatchQueue
    private let trimAction: () -> Void

    var hasPendingTrim: Bool { workItem != nil }

    init(
        queue: DispatchQueue = .main,
        trimAction: @escaping () -> Void
    ) {
        self.queue = queue
        self.trimAction = trimAction
    }

    deinit {
        workItem?.cancel()
    }

    func schedule(delay: TimeInterval = 0.35) {
        guard !isStopped else { return }
        workItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.workItem = nil
            self.trimAction()
        }
        workItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func stop() {
        isStopped = true
        workItem?.cancel()
        workItem = nil
    }

    static func performStandardTrim(client: PinClipClient?) {
        URLCache.shared.removeAllCachedResponses()
        client?.trimMemory()
        malloc_zone_pressure_relief(nil, 0)
    }
}
