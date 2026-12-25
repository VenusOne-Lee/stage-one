import XCTest
@testable import StageOneCore

/// SO-156: the lane guard doesn't fight apps or macOS.
final class LaneGuardLimitTests: XCTestCase {
    private func layout(_ edge: ScreenEdge) -> ScreenLayout {
        ScreenLayout(displayID: "d", frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                     visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 800), stripEdge: edge)
    }

    func testStopsAfterThreeTriesThenRests() {
        var limiter = CorrectionLimiter()
        XCTAssertEqual(limiter.attempt(1, now: 0), .go)
        XCTAssertEqual(limiter.attempt(1, now: 0.25), .wait(0.25))
        XCTAssertEqual(limiter.attempt(1, now: 0.5), .go)
        XCTAssertEqual(limiter.attempt(1, now: 1.5), .wait(1))
        XCTAssertEqual(limiter.attempt(1, now: 2.5), .go)
        XCTAssertEqual(limiter.attempt(1, now: 3), .giveUp)
        XCTAssertEqual(limiter.attempt(1, now: 20), .giveUp)
        XCTAssertEqual(limiter.attempt(2, now: 20), .go, "other windows aren't affected")
        XCTAssertEqual(limiter.attempt(1, now: 33), .go)
    }

    func testAUserMoveOrTimeStartsOver() {
        var limiter = CorrectionLimiter()
        _ = limiter.attempt(1, now: 0)
        limiter.reset(1)
        XCTAssertEqual(limiter.attempt(1, now: 0.1), .go)
        XCTAssertEqual(limiter.attempt(1, now: 6), .go)
        XCTAssertEqual(limiter.attempt(1, now: 6.5), .go, "counted from the start again")
    }

    func testCorrectionIsStable() throws {
        for edge in ScreenEdge.allCases {
            for min in [CGSize.zero, CGSize(width: 1400, height: 790)] {
                let l = layout(edge)
                let once = try XCTUnwrap(LaneGuard.correction(for: l.visibleFrame, in: l, minSize: min))
                XCTAssertNil(LaneGuard.correction(for: once, in: l, minSize: min), "\(edge) \(min)")
            }
        }
    }

    func testTooTallWindowKeepsItsTitleBarOnScreen() throws {
        let l = layout(.bottom)
        let f = try XCTUnwrap(LaneGuard.correction(for: CGRect(x: 100, y: 60, width: 600, height: 790), in: l,
                                                   minSize: CGSize(width: 0, height: 790)))
        XCTAssertEqual(f.minY, 25)
    }

    func testFullScreenIsLeftAlone() {
        XCTAssertNil(LaneGuard.correction(for: CGRect(x: 0, y: 0, width: 1440, height: 900), in: layout(.left)))
    }

    func testMacOSHalvesMoveToTheUsableHalves() throws {
        let l = layout(.left)
        let left = try XCTUnwrap(LaneGuard.correction(for: CGRect(x: 0, y: 25, width: 720, height: 800), in: l))
        let right = try XCTUnwrap(LaneGuard.correction(for: CGRect(x: 724, y: 33, width: 708, height: 784), in: l))
        XCTAssertEqual(left, SnapZone.leftHalf.frame(in: l.usableFrame))
        XCTAssertEqual(right, SnapZone.rightHalf.frame(in: l.usableFrame))
        XCTAssertFalse(left.intersects(right))
        XCTAssertNil(LaneGuard.correction(for: left, in: l))
        XCTAssertNil(LaneGuard.correction(for: right, in: l))
    }
}

/// SO-156: layouts respect minimum sizes and keep windows in their slots.
final class LayoutMinSizeTests: XCTestCase {
    let area = CGRect(x: 204, y: 25, width: 1236, height: 800)

    private func check(_ kind: LayoutKind, _ mins: [CGSize], line: UInt = #line) throws -> [CGRect] {
        let f = try XCTUnwrap(LayoutEngine.frames(for: kind, count: mins.count, in: area, minSizes: mins), line: line)
        XCTAssertEqual(f.count, mins.count, line: line)
        for (i, a) in f.enumerated() {
            XCTAssertTrue(area.contains(a), "\(a)", line: line)
            XCTAssertGreaterThanOrEqual(a.width, mins[i].width, line: line)
            XCTAssertGreaterThanOrEqual(a.height, mins[i].height, line: line)
            for b in f[(i + 1)...] { XCTAssertFalse(a.intersects(b), "\(a) \(b)", line: line) }
        }
        return f
    }

    func testOthersMakeRoom() throws {
        let f = try check(.halves, [CGSize(width: 400, height: 300), CGSize(width: 801, height: 300)])
        XCTAssertEqual(f[1].width, 801)
        _ = try check(.thirds, [CGSize(width: 500, height: 0), CGSize(width: 0, height: 0), CGSize(width: 480, height: 0)])
        _ = try check(.focus, [CGSize(width: 300, height: 0), CGSize(width: 600, height: 500), CGSize(width: 0, height: 100)])
        _ = try check(.grid, [CGSize(width: 700, height: 500), .zero, .zero, CGSize(width: 400, height: 200), .zero])
    }

    func testTurnsOnItsSideWhenTooWide() throws {
        let wide = CGSize(width: 900, height: 300)
        let f = try check(.halves, [wide, wide])
        XCTAssertEqual(f[0].minX, f[1].minX)
        _ = try check(.grid, [wide, wide])
    }

    func testImpossibleMinimumsStillGiveSlotsInTheArea() throws {
        let huge = CGSize(width: 1200, height: 780)
        for kind in LayoutKind.allCases where kind != .free {
            let f = try XCTUnwrap(LayoutEngine.frames(for: kind, count: 3, in: area, minSizes: [huge, huge, huge]))
            XCTAssertEqual(f.count, 3)
            for r in f { XCTAssertTrue(area.contains(r), "\(kind) \(r)") }
        }
    }

    func testSlotsSurviveOpeningClosingAndFocus() {
        XCTAssertEqual(LayoutSlots.order([], windows: [3, 1, 2]), [3, 1, 2])
        XCTAssertEqual(LayoutSlots.order([3, 1, 2], windows: [9, 2, 3, 1]), [3, 1, 2, 9])
        XCTAssertEqual(LayoutSlots.order([3, 1, 2], windows: [2, 3]), [3, 2])
    }
}
