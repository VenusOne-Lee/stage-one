import AppKit
import ApplicationServices
import StageOneCore

/// SO-152: stands between Stage One and other apps' Accessibility. The first call that times out
/// marks its app as hung; later calls return `.cannotComplete` at once instead of waiting again.
/// A probe off the main thread notices when the app answers. Moves asked for in the meantime
/// are then made, so a window that couldn't be parked or brought back still ends up in place.
///
/// Used from the main thread and from `WindowText`'s background reads, hence the lock.
final class AXGate: @unchecked Sendable {
    static let shared = AXGate()

    private struct Move {
        let element: AXUIElement
        var position: CGPoint?
        var size: CGSize?
    }

    private let lock = NSLock()
    private var backoff = AppBackoff()
    private var moves: [pid_t: [Move]] = [:]

    private init() {
        // On the system-wide element the timeout applies to every element without its own.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), AX.messagingTimeout)
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// `.cannotComplete` also comes back at once from an app that is launching or quitting;
    /// only a call that used up its wait means the app is hung.
    private static func timedOut(_ err: AXError, since start: TimeInterval) -> Bool {
        err == .cannotComplete && now - start >= Double(AX.messagingTimeout) * 0.8
    }

    private func owner(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    func isHung(_ pid: pid_t) -> Bool { lock.withLock { backoff.isHung(pid) } }

    func call(_ element: AXUIElement, _ body: () -> AXError) -> AXError {
        guard let pid = owner(of: element) else { return body() }
        if isHung(pid) { return .cannotComplete }
        let start = Self.now
        let err = body()
        if Self.timedOut(err, since: start), let delay = lock.withLock({ backoff.timedOut(pid, at: Self.now) }) {
            scheduleProbe(pid, after: delay)
        }
        return err
    }

    private func scheduleProbe(_ pid: pid_t, after delay: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { self.probe(pid) }
    }

    private func probe(_ pid: pid_t) {
        guard isHung(pid) else { return }
        let start = Self.now
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(AX.application(pid), kAXRoleAttribute as CFString, &value)
        if Self.timedOut(err, since: start) {
            if let next = lock.withLock({ backoff.probeFailed(pid) }) { scheduleProbe(pid, after: next) }
            return
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.recovered(pid) } }
    }

    // MARK: Moves

    /// Remembers where a hung app's window should go. The latest wish wins.
    func keepMove(_ element: AXUIElement, position: CGPoint? = nil, size: CGSize? = nil) {
        guard let pid = owner(of: element) else { return }
        lock.withLock {
            guard backoff.isHung(pid) else { return }
            var list = moves[pid] ?? []
            let i = list.firstIndex { CFEqual($0.element, element) }
            var move = i.map { list[$0] } ?? Move(element: element)
            move.position = position ?? move.position
            move.size = size ?? move.size
            if let i { list[i] = move } else { list.append(move) }
            moves[pid] = list
        }
    }

    @MainActor
    private func recovered(_ pid: pid_t) {
        let waiting: [Move] = lock.withLock {
            backoff.recovered(pid, at: Self.now)
            return moves.removeValue(forKey: pid) ?? []
        }
        for m in waiting {
            // Size, position, size: see `WindowMover.setFrame`.
            if let s = m.size { AX.setSize(m.element, s) }
            if let p = m.position { AX.setPosition(m.element, p) }
            if let s = m.size { AX.setSize(m.element, s) }
        }
        AXRecovery.handler?(pid)
    }

    /// Stage One is stopping and may be about to quit: hand every waiting move to its app now.
    /// macOS queues the request, so an app that wakes up later can still act on it.
    @MainActor
    func sendWaitingMoves() {
        let waiting = lock.withLock { moves.values.flatMap { $0 } }
        for m in waiting {
            AXUIElementSetMessagingTimeout(m.element, 0.05)
            if var s = m.size, let v = AXValueCreate(.cgSize, &s) {
                AXUIElementSetAttributeValue(m.element, kAXSizeAttribute as CFString, v)
            }
            if var p = m.position, let v = AXValueCreate(.cgPoint, &p) {
                AXUIElementSetAttributeValue(m.element, kAXPositionAttribute as CFString, v)
            }
            AXUIElementSetMessagingTimeout(m.element, 0)  // back to the process-wide timeout
        }
    }

    /// The app quit.
    func forget(_ pid: pid_t) {
        lock.withLock {
            backoff.forget(pid)
            moves[pid] = nil
        }
    }
}

/// Called on the main thread when a hung app answers again.
@MainActor
enum AXRecovery {
    static var handler: (@MainActor (pid_t) -> Void)?
}
