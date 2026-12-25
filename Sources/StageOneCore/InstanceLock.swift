import Foundation

/// SO-158: only one Stage One may move windows. The running copy holds a lock on a small file
/// for its whole life; the kernel drops it however the process ends, so it can't go stale.
/// The watchdog holds it too while it puts windows back after a crash.
public final class InstanceLock {
    public enum Phase: String, Sendable {
        case running
        /// Putting windows back; the lock is about to be free.
        case closing
    }

    public struct Holder: Equatable, Sendable {
        public var pid: Int32
        public var phase: Phase

        public init(pid: Int32, phase: Phase) {
            self.pid = pid
            self.phase = phase
        }
    }

    public enum Attempt {
        case acquired(InstanceLock)
        case held
        /// The file couldn't be opened, so nothing is known. Better to run than to refuse.
        case unavailable
    }

    /// What a new copy does when the lock is held.
    public enum Step: Equatable, Sendable {
        case wait
        /// Let the running copy show itself, and exit.
        case handOver
    }

    /// How long a new copy waits for one that is closing (a quit, or a relaunch after an update).
    public static let patience: TimeInterval = 10

    public static var file: URL { IPC.supportDirectory.appendingPathComponent("instance.lock") }

    private var descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { release() }

    public static func acquire(phase: Phase, at url: URL = file) -> Attempt {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Close-on-exec: a child process (the watchdog) must not keep the lock alive.
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            return busy ? .held : .unavailable
        }
        let lock = InstanceLock(descriptor: fd)
        lock.mark(phase)
        return .acquired(lock)
    }

    /// Says in the file who holds the lock and whether it's about to be free.
    public func mark(_ phase: Phase) {
        guard descriptor >= 0 else { return }
        let bytes = Array("\(ProcessInfo.processInfo.processIdentifier) \(phase.rawValue)\n".utf8)
        _ = ftruncate(descriptor, 0)
        _ = pwrite(descriptor, bytes, bytes.count, 0)
    }

    public func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    public static func holder(at url: URL = file) -> Holder? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let parts = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard parts.count == 2, let pid = Int32(parts[0]), let phase = Phase(rawValue: String(parts[1])) else { return nil }
        return Holder(pid: pid, phase: phase)
    }

    public static func step(holder: Holder?, waited: TimeInterval) -> Step {
        if holder?.phase == .running || waited >= patience { return .handOver }
        return .wait
    }
}
