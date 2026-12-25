import XCTest
@testable import StageOneCore

/// SO-151: where windows park, whose focus change it was, stacking, and the switch motion.
final class SwitchingTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let window = CGRect(x: 300, y: 100, width: 800, height: 600)

    private func shown(_ origin: CGPoint?, _ size: CGSize, on displays: [CGRect]) -> CGFloat {
        guard let origin else { return .infinity }
        return displays.reduce(0) { $0 + $1.overlapArea(with: CGRect(origin: origin, size: size)) }
    }

    // MARK: Parking

    func testOneDisplayUsesTheBottomRightCorner() {
        XCTAssertEqual(ParkingCorner.spot(for: window, displays: [main]), CGPoint(x: 1439, y: 899))
        XCTAssertNil(ParkingCorner.spot(for: window, displays: []))
    }

    func testCornerAvoidsTheDisplayOnTheRight() {
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        XCTAssertEqual(ParkingCorner.spot(for: window, displays: [main, right]), CGPoint(x: -799, y: 899))
        let onRight = window.offsetBy(dx: 1600, dy: 0)
        XCTAssertEqual(ParkingCorner.spot(for: onRight, displays: [main, right]), CGPoint(x: 3359, y: 1079))
    }

    func testUnevenDisplaysNeverUseACornerOnNoDisplay() {
        // The corner of the union (3360, 1500) lies on neither display.
        let tallLeft = CGRect(x: 0, y: 0, width: 1440, height: 1500)
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        for x in [100.0, 1600.0] {
            let spot = ParkingCorner.spot(for: CGRect(x: x, y: 50, width: 800, height: 600), displays: [tallLeft, right])
            XCTAssertEqual(shown(spot, window.size, on: [tallLeft, right]), 1)
        }
    }

    func testMiddleDisplayBorrowsAnOuterCorner() {
        let left = main.offsetBy(dx: -1440, dy: 0), right = main.offsetBy(dx: 1440, dy: 0)
        let all = [main, left, right]
        XCTAssertEqual(shown(ParkingCorner.spot(for: window, displays: all), window.size, on: all), 1)
    }

    func testEveryCornerIsRecognised() {
        let right = CGRect(x: 1440, y: -200, width: 1920, height: 1080)
        for display in [main, right] {
            for corner in ParkingCorner.allCases {
                for sliver in [CGFloat(0), 1] {
                    let origin = corner.origin(for: window.size, on: display, sliver: sliver)
                    XCTAssertTrue(ParkingCorner.isParked(CGRect(origin: origin, size: window.size), displays: [display]))
                }
            }
        }
        XCTAssertTrue(ParkingCorner.isParked(CGRect(x: 1439, y: 862, width: 800, height: 600), displays: [main]), "nudged up by macOS")
        // Seen on a real Mac: a Finder window, whose title bar holds a toolbar.
        XCTAssertTrue(ParkingCorner.isParked(CGRect(x: 1799, y: 1117, width: 920, height: 436),
                                             displays: [CGRect(x: 0, y: 0, width: 1800, height: 1169)]))
    }

    func testVisibleWindowsAreNotParked() {
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        XCTAssertFalse(ParkingCorner.isParked(window, displays: [main]))
        // Low on the right display and flush with its left edge, next to the main display's corner.
        XCTAssertFalse(ParkingCorner.isParked(CGRect(x: 1440, y: 870, width: 800, height: 600), displays: [main, right]))
        // Dragged most of the way off the bottom, title bar still showing.
        XCTAssertFalse(ParkingCorner.isParked(CGRect(x: 300, y: 870, width: 800, height: 600), displays: [main]))
    }

    // MARK: Focus

    private func deliberate(at t: TimeInterval, input: TimeInterval, lost: TimeInterval? = nil, asked: TimeInterval? = nil) -> Bool {
        FocusIntent.isDeliberate(focusedAt: t, lastInputAt: input, lostAt: lost, askedAt: asked)
    }

    func testDockClickSwitches() {
        XCTAssertTrue(deliberate(at: 10, input: 9.9))
        XCTAssertTrue(deliberate(at: 10, input: 4), "focus moved by a script")
    }

    func testClosingAWindowDoesNotSwitch() {
        XCTAssertFalse(deliberate(at: 10, input: 9.8, lost: 9.95))
        XCTAssertFalse(deliberate(at: 10, input: 9.8, lost: 10.05), "quit reported after the focus change")
    }

    func testFocusSettlingAtLaunchDoesNotSwitch() {
        let opened = { (t: TimeInterval, input: TimeInterval) in
            FocusIntent.isDeliberate(focusedAt: t, lastInputAt: input, lostAt: nil, askedAt: nil, startedAt: 10)
        }
        XCTAssertFalse(opened(12, 9.8), "macOS gives focus back to the app that was in front")
        XCTAssertTrue(opened(12, 11.9), "a Dock click")
        XCTAssertTrue(opened(20, 9.8), "long after launch")
    }

    func testDockClickAfterClosingAWindowSwitches() {
        XCTAssertTrue(deliberate(at: 10.4, input: 10.3, lost: 10))
        XCTAssertTrue(deliberate(at: 15, input: 9.9, lost: 10))
    }

    func testOwnFocusIsNotTheUsers() {
        XCTAssertFalse(deliberate(at: 10.2, input: 9.99, asked: 10))
        XCTAssertTrue(deliberate(at: 10.6, input: 10.5, asked: 10))
        // An earlier switch's app activates late, after the next shortcut.
        XCTAssertFalse(deliberate(at: 10.4, input: 10.29, asked: 10.3))
    }

    // MARK: Stacking and closing

    func testRestackFollowsRealOrderAndKeepsUnknownWindowsBehind() {
        var d = Desk()
        let g = d.addGroup(named: "A", windowIDs: [1, 2, 3, 4])
        d.restack(g.id, frontToBack: [9, 3, 1, 3])
        XCTAssertEqual(d.groups[0].windowIDs, [3, 1, 2, 4])
    }

    func testRestackLeavesLayoutSlotsAlone() {
        var d = Desk()
        let g = d.addGroup(named: "A", windowIDs: [1, 2])
        d.groups[0].layout = .halves
        d.restack(g.id, frontToBack: [2, 1])
        XCTAssertEqual(d.groups[0].windowIDs, [1, 2])
    }

    func testClosingTheStageKeepsItsWindows() {
        var d = Desk()
        d.addGroup(named: "A", windowIDs: [1])
        let b = d.addGroup(named: "B", windowIDs: [2])
        let c = d.addGroup(named: "C", windowIDs: [3])
        d.activeID = b.id
        XCTAssertTrue(d.close(b.id))
        XCTAssertEqual(d.activeID, c.id)
        XCTAssertEqual(d.active?.windowIDs, [2, 3], "windows that were on stage stay in front")
        XCTAssertTrue(d.close(d.groups[0].id))
        XCTAssertEqual(d.active?.windowIDs, [2, 3, 1])
        XCTAssertFalse(d.close(c.id), "the last group stays")
        XCTAssertEqual(d.groups.count, 1)
    }

    // MARK: Motion

    func testMotionStartsTowardsTheStripWithoutLeavingTheDisplay() {
        XCTAssertEqual(SwitchMotion.start(for: window, from: .left, on: main), CGPoint(x: 252, y: 100))
        XCTAssertEqual(SwitchMotion.start(for: window, from: .right, on: main), CGPoint(x: 348, y: 100))
        XCTAssertEqual(SwitchMotion.start(for: main, from: .left, on: main), .zero)
        XCTAssertEqual(SwitchMotion.start(for: main, from: .right, on: main), .zero)
        let hanging = window.offsetBy(dx: -400, dy: 0)
        XCTAssertEqual(SwitchMotion.start(for: hanging, from: .left, on: main), hanging.origin)
    }
}
