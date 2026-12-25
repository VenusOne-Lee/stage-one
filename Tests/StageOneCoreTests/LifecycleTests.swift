import XCTest
@testable import StageOneCore

/// SO-158: pause, resume and recover cleanly.
final class LifecycleTests: XCTestCase {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("so158-\(UUID().uuidString)/file")
    }

    // MARK: Hooks

    func testInstallingAgainLeavesOneOfEachHook() {
        var hooks = HookList<(Int) -> Void>()
        var first: [Int] = [], second: [Int] = []
        for round in 1...5 {  // pause and resume, five times
            hooks.append { first.append($0 * round) }
            hooks.append { second.append($0) }
        }
        XCTAssertEqual(hooks.count, 2)
        hooks.forEach { $0(10) }
        XCTAssertEqual(first, [50], "the newest hook from a line replaces the older ones")
        XCTAssertEqual(second, [10])
    }

    func testHooksRunInTheOrderTheyWereFirstAdded() {
        var hooks = HookList<() -> Void>()
        var order: [String] = []
        for _ in 0..<2 {
            hooks.append { order.append("a") }
            hooks.append { order.append("b") }
        }
        hooks.forEach { $0() }
        XCTAssertEqual(order, ["a", "b"])
    }

    // MARK: Run log

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ kind: RunLog.Kind, _ pid: Int32 = 7, after seconds: TimeInterval = 0) -> RunLog.Entry {
        RunLog.Entry(date: t0.addingTimeInterval(seconds), kind: kind, pid: pid, detail: "")
    }

    func testEntryRoundTripsAsOneLine() {
        let e = RunLog.Entry(date: t0, kind: .stop, pid: 42, detail: "quit, asked by System Settings")
        XCTAssertEqual(RunLog.Entry(line: e.line), e)
        XCTAssertEqual(RunLog.Entry(line: entry(.start).line), entry(.start))
        XCTAssertFalse(RunLog.Entry(date: t0, kind: .note, pid: 1, detail: "two\nlines").line.contains("\n"))
        XCTAssertNil(RunLog.Entry(line: "not a log line"))
    }

    func testCleanQuitIsNotUnexpected() {
        let log = [entry(.start), entry(.note, after: 1), entry(.stop, after: 2)]
        XCTAssertEqual(RunLog.lastEnding(in: log, bootedAt: nil), .clean)
        XCTAssertEqual(RunLog.ending(of: 7, in: log), .clean)
    }

    func testMissingStopIsUnexpected() {
        XCTAssertEqual(RunLog.lastEnding(in: [entry(.start)], bootedAt: nil), .unexpected(told: false))
        let answered = [entry(.start), entry(.unexpected, after: 5), entry(.told, after: 9)]
        XCTAssertEqual(RunLog.lastEnding(in: answered, bootedAt: nil), .unexpected(told: true))
    }

    func testAnotherRunsStopDoesNotCount() {
        let log = [entry(.start, 1), entry(.start, 2, after: 5), entry(.stop, 1, after: 6)]
        XCTAssertEqual(RunLog.ending(of: 2, in: log), .unexpected(told: false))
        XCTAssertEqual(RunLog.ending(of: 1, in: log), .clean)
        XCTAssertEqual(RunLog.ending(of: 3, in: log), .unknown)
    }

    func testReusedProcessIDLooksAtTheLatestRun() {
        let log = [entry(.start), entry(.stop, after: 1), entry(.start, after: 100)]
        XCTAssertEqual(RunLog.ending(of: 7, in: log), .unexpected(told: false))
    }

    func testMacGoingDownIsNotBlamedOnTheApp() {
        let booted = t0.addingTimeInterval(60)
        XCTAssertEqual(RunLog.lastEnding(in: [entry(.start)], bootedAt: booted), .macRestarted)
        // A crash the watchdog saw before the restart is still a crash.
        XCTAssertEqual(RunLog.lastEnding(in: [entry(.start), entry(.unexpected, after: 5)], bootedAt: booted), .unexpected(told: false))
        XCTAssertEqual(RunLog.lastEnding(in: [entry(.start, after: 90)], bootedAt: booted), .unexpected(told: false))
    }

    func testFirstLaunchHasNoEnding() {
        XCTAssertEqual(RunLog.lastEnding(in: [], bootedAt: nil), .unknown)
    }

    func testLogFileStaysSmall() {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for i in 0..<(RunLog.limit + 5) { RunLog.append(entry(.note, Int32(i)), to: url) }
        let entries = RunLog.read(url)
        XCTAssertEqual(entries.count, RunLog.limit)
        XCTAssertEqual(entries.last?.pid, Int32(RunLog.limit + 4))
    }

    // MARK: One copy at a time

    func testSecondCopyFindsTheLockHeldUntilTheFirstIsGone() {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        guard case .acquired(let first) = InstanceLock.acquire(phase: .running, at: url) else { return XCTFail("lock is free") }
        let me = ProcessInfo.processInfo.processIdentifier
        XCTAssertEqual(InstanceLock.holder(at: url), InstanceLock.Holder(pid: me, phase: .running))
        guard case .held = InstanceLock.acquire(phase: .running, at: url) else { return XCTFail("lock is held") }
        XCTAssertEqual(InstanceLock.holder(at: url)?.phase, .running, "a failed attempt leaves the holder's note alone")

        first.mark(.closing)
        XCTAssertEqual(InstanceLock.holder(at: url), InstanceLock.Holder(pid: me, phase: .closing))
        first.release()
        guard case .acquired(let second) = InstanceLock.acquire(phase: .running, at: url) else { return XCTFail("lock is free again") }
        second.release()
    }

    func testNewCopyHandsOverToARunningOneAndWaitsForAClosingOne() {
        let running = InstanceLock.Holder(pid: 1, phase: .running), closing = InstanceLock.Holder(pid: 1, phase: .closing)
        XCTAssertEqual(InstanceLock.step(holder: running, waited: 0), .handOver)
        XCTAssertEqual(InstanceLock.step(holder: closing, waited: 0), .wait)
        XCTAssertEqual(InstanceLock.step(holder: nil, waited: 1), .wait)
        XCTAssertEqual(InstanceLock.step(holder: closing, waited: InstanceLock.patience), .handOver)
    }
}
