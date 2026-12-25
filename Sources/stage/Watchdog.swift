import ArgumentParser
import Foundation
import StageOneCore

/// SO-131: `stage watchdog --pid <pid>` (hidden).
///
/// Stage One launches this from Contents/Helpers/stage at startup. It waits for the app's
/// process to exit. After a clean quit or an update the app has put its windows back and
/// logged its stop, so this only retries windows that didn't come back. After a crash or a `kill -9` it brings back every
/// window still listed in parked.json, says what happened and offers a restart (SO-158).
/// Each restart takes a click, so a crash at launch can't loop.
struct Watchdog: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watchdog",
        abstract: "Restore parked windows when Stage One exits.",
        shouldDisplay: false
    )

    @Option(help: "The Stage One process to watch.")
    var pid: Int32

    @Option(help: "Parked windows file (defaults to Stage One's parked.json).")
    var file: String?

    func run() throws {
        // Survive the signals that end the app from a terminal (Ctrl-C, closing the tab).
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        Self.waitForExit(of: pid)

        let url = file.map { URL(fileURLWithPath: $0) } ?? ParkedRestore.defaultFile
        let ending = RunLog.ending(of: pid, in: RunLog.read())
        if ending == .clean, !ParkedRestore.hasWork(file: url) { return }

        // Holding the lock makes a copy that is opened now wait until the windows are back. If one
        // already has it, that copy adopts the parked windows itself.
        var lock: InstanceLock?
        let giveUp = Date().addingTimeInterval(5)
        waiting: while Date() < giveUp {
            switch InstanceLock.acquire(phase: .closing) {
            case .acquired(let l):
                lock = l
                break waiting
            case .unavailable:
                break waiting
            case .held:
                break
            }
            if let holder = InstanceLock.holder(), holder.pid != pid { return }
            Thread.sleep(forTimeInterval: 0.05)  // the dead app's files are still being closed
        }
        let summary = ParkedRestore.restore(file: url)
        if !summary.isEmpty { try? FileHandle.standardError.write(contentsOf: Data((summary + "\n").utf8)) }
        guard case .unexpected = ending else {
            lock?.release()
            return
        }
        RunLog.append(.init(kind: .unexpected, pid: pid, detail: summary))
        lock?.release()

        // The file is gone once nothing is left in it.
        let restart = Self.offerRestart(allBack: !FileManager.default.fileExists(atPath: url.path))
        RunLog.append(.init(kind: .told, pid: pid, detail: restart ? "restart" : "not now"))
        if restart { Self.reopenApp() }
    }

    /// A system alert, because the app that would show it is gone. Waits for an answer.
    private static func offerRestart(allBack: Bool) -> Bool {
        let message = allBack
            ? "Your windows are back where they were. Restart Stage One to get your groups back."
            : "Some windows may still be off screen. Restart Stage One to bring them back."
        var response = CFOptionFlags(kCFUserNotificationCancelResponse)
        let failed = CFUserNotificationDisplayAlert(
            0, CFOptionFlags(kCFUserNotificationNoteAlertLevel), nil, nil, nil,
            "Stage One closed unexpectedly" as CFString,
            message as CFString,
            "Restart" as CFString, "Not now" as CFString, nil, &response)
        return failed == 0 && response & 0x3 == CFOptionFlags(kCFUserNotificationDefaultResponse)
    }

    /// The app this helper sits in: Stage One.app/Contents/Helpers/stage.
    private static func reopenApp() {
        guard let helper = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return }
        let app = helper.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app" else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [app.path]
        try? p.run()
    }

    /// Blocks until `pid` exits (kqueue process source), or returns at once if it is gone.
    static func waitForExit(of pid: Int32) {
        let done = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { done.signal() }
        source.resume()
        // The process may have exited before the source was armed.
        if kill(pid, 0) != 0 && errno == ESRCH { done.signal() }
        done.wait()
        source.cancel()
    }
}
