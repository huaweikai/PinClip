import Darwin
import Foundation

/// POSIX `flock`-based single-instance guard with DistributedNotification wakeup.
/// Ensures only one PinClip process owns the clipboard watcher & global hotkeys.
final class SingleInstanceGuard {
    #if DEBUG
    private static let wakeupNotification = Notification.Name("com.pinclip.app.debug.native.wakeup")
    #else
    private static let wakeupNotification = Notification.Name("com.pinclip.app.native.wakeup")
    #endif

    private var lockFd: Int32 = -1
    private var observer: NSObjectProtocol?

    func acquireOrWakeExisting(dataDir: String, onWakeup: @escaping () -> Void) -> Bool {
        let dirURL = URL(fileURLWithPath: dataDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let lockPath = dirURL.appendingPathComponent("pinclip-macos.lock").path

        let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            // If lock file cannot be opened for any reason, fail open rather than blocking launch.
            return true
        }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            DistributedNotificationCenter.default().postNotificationName(
                Self.wakeupNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return false
        }

        self.lockFd = fd
        self.observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.wakeupNotification,
            object: nil,
            queue: .main
        ) { _ in
            onWakeup()
        }
        return true
    }

    deinit {
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        if lockFd >= 0 {
            flock(lockFd, LOCK_UN)
            close(lockFd)
        }
    }
}
