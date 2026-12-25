import Foundation

/// SO-152: which apps have stopped answering Accessibility, and when to try them again.
///
/// One timed-out call marks an app as hung. From then on it is skipped, and a background probe
/// asks again after 0.5s, 1s, 2s and so on until it answers.
public struct AppBackoff: Sendable {
    public static let firstDelay: TimeInterval = 0.5
    public static let longestDelay: TimeInterval = 5
    /// An app that hangs again this soon after recovering carries on from its last delay.
    public static let relapseWindow: TimeInterval = 10

    private struct Entry: Sendable {
        var failures = 0
        var hung = false
        var probing = false
        var recoveredAt: TimeInterval?
    }

    private var entries: [Int32: Entry] = [:]

    public init() {}

    public func isHung(_ pid: Int32) -> Bool { entries[pid]?.hung ?? false }

    /// A call to the app timed out. Returns how long to wait before probing it, or nil when a
    /// probe is already on its way.
    public mutating func timedOut(_ pid: Int32, at now: TimeInterval) -> TimeInterval? {
        var e = entries[pid] ?? Entry()
        guard !e.hung else { return nil }
        if let r = e.recoveredAt, now - r > Self.relapseWindow { e.failures = 0 }
        e.hung = true
        e.failures += 1
        let start = !e.probing
        e.probing = true
        entries[pid] = e
        return start ? Self.delay(failures: e.failures) : nil
    }

    /// The probe timed out too. Returns the wait before the next one, or nil when the app has
    /// been forgotten and probing should stop.
    public mutating func probeFailed(_ pid: Int32) -> TimeInterval? {
        guard var e = entries[pid], e.hung else { return nil }
        e.failures += 1
        entries[pid] = e
        return Self.delay(failures: e.failures)
    }

    /// The probe got an answer.
    public mutating func recovered(_ pid: Int32, at now: TimeInterval) {
        guard var e = entries[pid] else { return }
        e.hung = false
        e.probing = false
        e.recoveredAt = now
        entries[pid] = e
    }

    /// The app quit.
    public mutating func forget(_ pid: Int32) { entries[pid] = nil }

    static func delay(failures: Int) -> TimeInterval {
        min(longestDelay, firstDelay * pow(2, Double(min(max(failures, 1), 10) - 1)))
    }
}

/// SO-152: retries for an app that answers but isn't ready yet, as many are while launching.
public enum ReadinessRetry {
    static let delays: [TimeInterval] = [0.25, 0.5, 1, 2, 4, 8]

    /// The wait before retry number `attempt` (from 0), or nil to give up until the app is next used.
    public static func delay(attempt: Int) -> TimeInterval? {
        delays.indices.contains(attempt) ? delays[attempt] : nil
    }
}
