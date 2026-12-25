import XCTest
@testable import StageOneCore

final class StageshotTests: XCTestCase {
    /// Presses and releases ⌥ at the given times (down, up pairs).
    private func taps(_ d: inout DoubleTapDetector, _ times: [(TimeInterval, TimeInterval)], others: Bool = false) -> Int {
        var fired = 0
        for (down, up) in times {
            if d.flagsChanged(option: true, others: others, at: down) { fired += 1 }
            if d.flagsChanged(option: false, others: others, at: up) { fired += 1 }
        }
        return fired
    }

    func testDoubleTapFiresOnce() {
        var d = DoubleTapDetector()
        XCTAssertEqual(taps(&d, [(0, 0.08), (0.2, 0.28)]), 1)
    }

    func testSlowSecondTapDoesNothing() {
        var d = DoubleTapDetector()
        XCTAssertEqual(taps(&d, [(0, 0.08), (0.6, 0.68)]), 0)
    }

    func testLongPressIsNotATap() {
        var d = DoubleTapDetector()
        XCTAssertEqual(taps(&d, [(0, 0.5), (0.6, 0.65)]), 0)
    }

    func testOtherModifierCancels() {
        var d = DoubleTapDetector()
        XCTAssertFalse(d.flagsChanged(option: true, others: false, at: 0))
        XCTAssertFalse(d.flagsChanged(option: true, others: true, at: 0.05))   // ⌘ joins
        XCTAssertFalse(d.flagsChanged(option: false, others: false, at: 0.1))
        XCTAssertEqual(taps(&d, [(0.2, 0.25)]), 0)
    }

    func testHoldingShiftDoesNothing() {
        var d = DoubleTapDetector()
        XCTAssertEqual(taps(&d, [(0, 0.08), (0.2, 0.28)], others: true), 0)
    }

    func testKeyBetweenTapsCancels() {
        var d = DoubleTapDetector()
        XCTAssertEqual(taps(&d, [(0, 0.08)]), 0)
        d.keyDown()
        XCTAssertEqual(taps(&d, [(0.2, 0.28)]), 0)
    }

    func testTripleTapFiresOnce() {
        var d = DoubleTapDetector()
        XCTAssertEqual(taps(&d, [(0, 0.05), (0.1, 0.15), (0.2, 0.25)]), 1)
    }

    func testSheetLayoutFitsAndKeepsShape() {
        for n in [1, 3, 7] {
            let sizes = (0..<n).map { CGSize(width: 1200 + $0 * 100, height: 800) }
            let r = SheetLayout.layout(for: sizes, width: 1600, gutter: 24)
            XCTAssertEqual(r.frames.count, n)
            for (f, s) in zip(r.frames, sizes) {
                XCTAssertGreaterThanOrEqual(f.minX, 24 - 0.001)
                XCTAssertLessThanOrEqual(f.maxX, 1600 - 24 + 0.001)
                XCTAssertLessThanOrEqual(f.maxY, r.size.height - 24 + 0.001)
                XCTAssertEqual(f.width / f.height, s.width / s.height, accuracy: 0.01)
            }
        }
    }

    func testSheetLayoutGrid() {
        let r = SheetLayout.layout(for: Array(repeating: CGSize(width: 100, height: 66), count: 3), width: 1000, gutter: 20)
        // Two columns, two rows.
        XCTAssertEqual(r.frames[0].minY, r.frames[1].minY)
        XCTAssertGreaterThan(r.frames[2].minY, r.frames[0].maxY)
        XCTAssertEqual(SheetLayout.layout(for: []).frames, [])
    }

    func testFolderName() {
        XCTAssertEqual(StageshotStore.folderName(for: Date(timeIntervalSince1970: 0)), "1970-01-01T00-00-00Z")
    }

    func testPruneKeepsNewestTenFromTheLastDay() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var folders = (0..<12).map { (name: "f\($0)", date: now.addingTimeInterval(Double(-$0) * 60)) }
        folders.append((name: "old", date: now.addingTimeInterval(-25 * 3600)))
        let drop = Set(StageshotStore.prune(folders, now: now))
        XCTAssertEqual(drop, ["f10", "f11", "old"])
        XCTAssertEqual(StageshotStore.prune([(name: "stale", date: now.addingTimeInterval(-90_000))], now: now), ["stale"])
    }
}
