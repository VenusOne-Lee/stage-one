import AppKit
import StageOneCore

/// SO-158: one running copy, and a record of why each run ended (`RunLog`).
@MainActor
enum Lifecycle {
    private static var lock: InstanceLock?
    private static var ended = false
    /// Set just before Sparkle quits the app to install an update.
    static var updating = false

    private static let pid = ProcessInfo.processInfo.processIdentifier
    private static let showYourself = Notification.Name("africa.venusone.StageOne.showYourself")

    // MARK: One copy

    /// Claims the right to run. False when another copy is running: that copy has been asked to
    /// show itself and this one should exit. Waits for a copy that is still closing, which is
    /// what Sparkle's relaunch and a quick quit-and-reopen look like.
    static func claim() -> Bool {
        let began = Date()
        while true {
            switch InstanceLock.acquire(phase: .running) {
            case .acquired(let l):
                lock = l
                return true
            case .unavailable:
                return true
            case .held:
                let holder = InstanceLock.holder()
                switch InstanceLock.step(holder: holder, waited: Date().timeIntervalSince(began)) {
                case .wait:
                    Thread.sleep(forTimeInterval: 0.1)
                case .handOver:
                    if let holder { NSRunningApplication(processIdentifier: holder.pid)?.activate() }
                    DistributedNotificationCenter.default().postNotificationName(showYourself, object: nil, userInfo: nil,
                                                                                 deliverImmediately: true)
                    RunLog.append(.init(kind: .note, pid: pid, detail: "second copy handed over to \(holder.map { String($0.pid) } ?? "the running one")"))
                    Thread.sleep(forTimeInterval: 0.3)  // let the notification leave before exiting
                    return false
                }
            }
        }
    }

    /// Calls `show` when a second copy is opened.
    static func onSecondCopy(_ show: @escaping @MainActor @Sendable () -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: showYourself, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { show() }
        }
    }

    // MARK: Start and stop

    /// Logs this start. Returns how the run before it ended.
    static func started() -> RunLog.Ending {
        let previous = RunLog.lastEnding(in: RunLog.read(), bootedAt: bootTime())
        note(FeedbackService.appVersion, kind: .start)
        return previous
    }

    static func note(_ detail: String, kind: RunLog.Kind = .note) {
        RunLog.append(.init(kind: kind, pid: pid, detail: detail))
    }

    /// The one way out: puts every window back, then records a clean stop. The stop comes last,
    /// so if putting windows back fails the watchdog still takes over.
    static func end(_ reason: String) {
        guard !ended else { return }
        ended = true
        lock?.mark(.closing)
        CrashSafety.restoreWindows()
        CommandServer.shared.stop()
        note(updating ? "update" : reason, kind: .stop)
    }

    /// "quit", plus who asked when it came from another process (macOS at log out, System
    /// Settings after a permission change, a script).
    static func quitReason() -> String {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEQuitApplication),
              let sender = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
              sender != pid else { return "quit" }
        return "quit, asked by \(NSRunningApplication(processIdentifier: sender)?.localizedName ?? "process \(sender)")"
    }

    private static func bootTime() -> Date? {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0, tv.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec))
    }
}
