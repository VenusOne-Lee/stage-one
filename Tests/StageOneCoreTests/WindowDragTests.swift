import XCTest
@testable import StageOneCore

/// SO-156: what a drag is, and what dropping it means.
final class WindowDragTests: XCTestCase {
    let start = CGRect(x: 300, y: 100, width: 800, height: 600)
    let title = CGPoint(x: 500, y: 112)

    private func motion(_ now: CGRect, grab: CGPoint? = nil, pointer: CGPoint) -> WindowDrag.Motion {
        WindowDrag.motion(from: start, to: now, grab: grab ?? title, pointer: pointer)
    }

    func testTitleBarDragIsAMove() {
        XCTAssertEqual(motion(start.offsetBy(dx: 40, dy: 10), pointer: CGPoint(x: 545, y: 124)), .move)
    }

    func testTinyMoveIsStill() {
        XCTAssertEqual(motion(start.offsetBy(dx: 2, dy: 1), pointer: CGPoint(x: 502, y: 113)), .still)
    }

    func testLeftAndTopEdgeResizesAreNotDrags() {
        let left = CGRect(x: 340, y: 100, width: 760, height: 600)
        XCTAssertEqual(motion(left, grab: CGPoint(x: 301, y: 400), pointer: CGPoint(x: 341, y: 400)), .resize)
        let top = CGRect(x: 300, y: 140, width: 800, height: 560)
        XCTAssertEqual(motion(top, grab: CGPoint(x: 700, y: 102), pointer: CGPoint(x: 700, y: 142)), .resize)
        // Grabbed a little further in, the opposite edge still gives it away.
        XCTAssertEqual(motion(left, grab: CGPoint(x: 308, y: 400), pointer: CGPoint(x: 348, y: 400)), .resize)
    }

    func testResizeIsRecognisedBeforeTheNewSizeArrives() {
        XCTAssertEqual(motion(start.offsetBy(dx: 40, dy: 0), grab: CGPoint(x: 301, y: 400), pointer: CGPoint(x: 341, y: 400)), .resize)
    }

    func testAppMovingItsOwnWindowIsUnrelated() {
        let now = start.offsetBy(dx: 200, dy: 0)
        XCTAssertEqual(motion(now, grab: CGPoint(x: 50, y: 50), pointer: CGPoint(x: 90, y: 50)), .unrelated)
        XCTAssertEqual(motion(now, pointer: title), .unrelated)
    }

    func testUntilingWhileDraggingIsAMove() {
        XCTAssertEqual(motion(CGRect(x: 420, y: 130, width: 500, height: 400), pointer: CGPoint(x: 600, y: 142)), .move)
        XCTAssertEqual(motion(CGRect(x: 300, y: 100, width: 500, height: 400), pointer: CGPoint(x: 505, y: 112)), .still)
    }

    func testStripBeatsSnapBeatsLane() {
        let drag = WindowDrag(windowID: 1, start: start)
        let end = start.offsetBy(dx: -200, dy: 0), group = UUID()
        XCTAssertEqual(drag.drop(end: end, target: .group(group), snap: .leftHalf), .strip(.group(group)))
        XCTAssertEqual(drag.drop(end: end, target: nil, snap: .leftHalf), .snap(.leftHalf))
        XCTAssertEqual(drag.drop(end: end, target: nil, snap: nil), .settle)
    }

    func testEscapeOrGoingBackDoesNothing() {
        var drag = WindowDrag(windowID: 1, start: start)
        XCTAssertEqual(drag.drop(end: start.offsetBy(dx: 1, dy: 1), target: .newGroup, snap: .fill), .nothing)
        drag.cancelled = true
        XCTAssertNil(drag.armed(.leftHalf))
        XCTAssertEqual(drag.drop(end: start.offsetBy(dx: -200, dy: 0), target: .newGroup, snap: .fill), .settle)
    }

    func testStartingInAZoneDoesNotSnapUntilThePointerLeavesIt() {
        var drag = WindowDrag(windowID: 1, start: start, homeZone: .fill)
        XCTAssertNil(drag.armed(.fill))
        XCTAssertNil(drag.armed(nil))
        XCTAssertEqual(drag.armed(.fill), .fill)
    }

    func testStripHitPicksTheNearestTile() {
        let a = UUID(), b = UUID()
        let tiles = [a: CGRect(x: 12, y: 0, width: 180, height: 100), b: CGRect(x: 12, y: 114, width: 180, height: 100)]
        let slot = CGRect(x: 12, y: 228, width: 150, height: 60)
        func hit(_ y: CGFloat) -> StripTarget? { StripHit.target(at: CGPoint(x: 50, y: y), tiles: tiles, newSlot: slot) }
        XCTAssertEqual(hit(50), .group(a))
        XCTAssertEqual(hit(106), .group(a))
        XCTAssertEqual(hit(108), .group(b))
        XCTAssertEqual(hit(240), .newGroup)
        XCTAssertNil(hit(300))
        XCTAssertNil(StripHit.target(at: CGPoint(x: 50, y: 240), tiles: tiles, newSlot: nil))
    }

    func testSnapMemoryGivesTheFirstSizeBack() {
        var memory = SnapMemory()
        let free = CGSize(width: 700, height: 500), left = CGSize(width: 600, height: 784), fill = CGSize(width: 1220, height: 784)
        memory.snapped(1, from: free, to: left)
        memory.snapped(1, from: left, to: fill)
        XCTAssertEqual(memory.original(1, now: fill), free)
        XCTAssertNil(memory.original(1, now: CGSize(width: 900, height: 784)), "resized by hand since")
        memory.settled(1, at: CGSize(width: 1200, height: 784))
        XCTAssertEqual(memory.original(1, now: CGSize(width: 1200, height: 784)), free)
        memory.keepOnly([2])
        XCTAssertNil(memory.original(1, now: CGSize(width: 1200, height: 784)))
    }

    func testRestoredSizeStaysUnderThePointer() {
        let r = SnapMemory.restored(CGRect(x: 200, y: 60, width: 1200, height: 784), to: CGSize(width: 600, height: 400),
                                    pointer: CGPoint(x: 1100, y: 70))
        XCTAssertEqual(r, CGRect(x: 650, y: 60, width: 600, height: 400))
    }

    func testSpringDoesNotChain() {
        var spring = SpringLoad()
        XCTAssertTrue(spring.canArm(at: CGPoint(x: 50, y: 50)))
        spring.sprung(at: CGPoint(x: 50, y: 50))
        XCTAssertFalse(spring.canArm(at: CGPoint(x: 55, y: 60)))
        XCTAssertTrue(spring.canArm(at: CGPoint(x: 50, y: 90)))
        XCTAssertTrue(spring.canArm(at: CGPoint(x: 50, y: 50)))
    }
}

/// SO-156: snapping on real display setups.
final class SnapEdgeTests: XCTestCase {
    let off = NativeTiling(sides: false, top: false)
    let on = NativeTiling(sides: true, top: true)
    let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)

    private func layout(_ edge: ScreenEdge = .left, mode: OverlapMode = .reserve) -> ScreenLayout {
        ScreenLayout(displayID: "d", frame: main, visibleFrame: CGRect(x: 0, y: 37, width: 1440, height: 800), stripEdge: edge, mode: mode)
    }

    private func zone(_ x: CGFloat, _ y: CGFloat, _ l: ScreenLayout, _ displays: [CGRect]? = nil, _ native: NativeTiling? = nil) -> SnapZone? {
        SnapZone.zone(for: CGPoint(x: x, y: y), in: l, displays: displays ?? [main], native: native ?? off)
    }

    func testOuterEdges() {
        XCTAssertEqual(zone(206, 400, layout()), .leftHalf)
        XCTAssertEqual(zone(1439, 400, layout()), .rightHalf)
        XCTAssertEqual(zone(700, 0, layout()), .fill, "slammed into a tall menu bar")
        XCTAssertNil(zone(700, 400, layout()))
        XCTAssertNil(zone(100, 400, layout()), "over the strip")
    }

    func testSharedEdgeIsNotAScreenEdge() {
        XCTAssertNil(zone(1439, 400, layout(), [main, right]))
        XCTAssertEqual(zone(206, 400, layout(), [main, right]), .leftHalf)
        let above = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        XCTAssertNil(zone(700, 38, layout(), [main, above]))
        // The strip sits between the usable area and the other display.
        XCTAssertEqual(zone(1235, 400, layout(.right), [main, right]), .rightHalf)
    }

    func testMacOSTilingShowsTheOnlyGhostAtItsEdges() {
        XCTAssertNil(zone(1439, 400, layout(), nil, on))
        XCTAssertNil(zone(700, 38, layout(), nil, on))
        XCTAssertNil(zone(2, 400, layout(mode: .overlap), nil, on))
        XCTAssertEqual(zone(206, 400, layout(), nil, on), .leftHalf, "macOS doesn't tile at the strip")
    }

    func testBigWindowSnapsInwards() {
        let area = CGRect(x: 204, y: 25, width: 1236, height: 800)
        let f = SnapZone.rightHalf.frame(in: area, minSize: CGSize(width: 900, height: 0))
        XCTAssertEqual(f, CGRect(x: 532, y: 33, width: 900, height: 784))
        XCTAssertEqual(SnapZone.leftHalf.frame(in: area).maxX + 8, SnapZone.rightHalf.frame(in: area).minX)
    }
}
