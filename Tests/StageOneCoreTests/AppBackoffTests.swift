import XCTest
@testable import StageOneCore

/// SO-152: hung apps are skipped and retried.
final class AppBackoffTests: XCTestCase {
    func testOneTimeoutSkipsTheAppAndOnlyThatApp() {
        var b = AppBackoff()
        XCTAssertFalse(b.isHung(1))
        XCTAssertEqual(b.timedOut(1, at: 0), 0.5)
        XCTAssertTrue(b.isHung(1))
        XCTAssertFalse(b.isHung(2))
    }

    func testOnlyOneProbeRunsAtATime() {
        var b = AppBackoff()
        XCTAssertNotNil(b.timedOut(1, at: 0))
        XCTAssertNil(b.timedOut(1, at: 0.1))
    }

    func testProbesSlowDownToALimit() {
        var b = AppBackoff()
        _ = b.timedOut(1, at: 0)
        XCTAssertEqual((0..<5).map { _ in b.probeFailed(1) }, [1, 2, 4, 5, 5])
        for _ in 0..<100 { _ = b.probeFailed(1) }
        XCTAssertEqual(b.probeFailed(1), 5)
    }

    func testRecoveryLetsCallsThroughAgain() {
        var b = AppBackoff()
        _ = b.timedOut(1, at: 0)
        b.recovered(1, at: 1)
        XCTAssertFalse(b.isHung(1))
    }

    func testRelapseContinuesFromTheLastDelay() {
        var b = AppBackoff()
        _ = b.timedOut(1, at: 0)
        _ = b.probeFailed(1)
        b.recovered(1, at: 2)
        XCTAssertEqual(b.timedOut(1, at: 3), 2)
        b.recovered(1, at: 6)
        XCTAssertEqual(b.timedOut(1, at: 60), 0.5, "a fresh hang starts over")
    }

    func testForgettingAnAppStopsProbing() {
        var b = AppBackoff()
        _ = b.timedOut(1, at: 0)
        b.forget(1)
        XCTAssertNil(b.probeFailed(1))
        XCTAssertFalse(b.isHung(1))
    }

    func testReadinessRetriesEnd() {
        XCTAssertEqual(ReadinessRetry.delay(attempt: 0), 0.25)
        XCTAssertNotNil(ReadinessRetry.delay(attempt: 5))
        XCTAssertNil(ReadinessRetry.delay(attempt: 6))
    }
}
