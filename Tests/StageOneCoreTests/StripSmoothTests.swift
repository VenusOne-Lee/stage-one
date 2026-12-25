import XCTest
@testable import StageOneCore

/// SO-157: VoiceOver labels, the capture queue, picture sizes and pointer zones.
final class StripSmoothTests: XCTestCase {
    func testLabel() {
        XCTAssertEqual(StripSpeech.label(name: "Client work", number: 2, apps: ["Safari", "Notes", "Safari"]),
                       "Client work, stage 2, 3 windows: Safari, Notes")
        XCTAssertEqual(StripSpeech.label(name: "Mail", number: 1, apps: ["Mail"], fullScreen: true),
                       "Mail, stage 1, 1 window: Mail, full screen")
        XCTAssertEqual(StripSpeech.label(name: "New group", number: 12, apps: []), "New group, stage 12, empty")
        XCTAssertEqual(StripSpeech.label(name: "More", number: 3, apps: ["A", "B", "C", "D", "E", "F"]),
                       "More, stage 3, 6 windows: A, B, C, D and 2 more")
    }

    func testRequestsDuringACaptureWaitInsteadOfBeingDropped() {
        var q = CaptureQueue()
        XCTAssertNil(q.add([]))
        XCTAssertEqual(q.add([1, 2]), [1, 2])
        XCTAssertNil(q.add([2, 3]))
        XCTAssertNil(q.add([3, 4]))
        XCTAssertEqual(q.finish(), [2, 3, 4])
        XCTAssertNil(q.finish())
        XCTAssertEqual(q.add([1]), [1])
    }

    func testPictureCoversTheTileWithoutWaste() {
        let wide = TilePicture.pixels(window: CGSize(width: 1440, height: 900))
        XCTAssertGreaterThanOrEqual(wide.width, 300)
        XCTAssertGreaterThanOrEqual(wide.height, 192)
        XCTAssertLessThan(wide.width, 320)
        // Never larger than the window itself on a Retina display.
        XCTAssertEqual(TilePicture.pixels(window: CGSize(width: 60, height: 40)), CGSize(width: 120, height: 80))
        XCTAssertLessThanOrEqual(TilePicture.pixels(window: CGSize(width: 3000, height: 100)).width, 640)
        XCTAssertEqual(TilePicture.pixels(window: .zero), CGSize(width: 16, height: 16))
    }

    func testFingerprint() {
        XCTAssertNil(TilePicture.fingerprint(Data()))
        XCTAssertNil(TilePicture.fingerprint(Data(count: 64)))
        let a = Data([0, 0, 0, 255]), b = Data([0, 0, 1, 255])
        XCTAssertNotNil(TilePicture.fingerprint(a))
        XCTAssertEqual(TilePicture.fingerprint(a), TilePicture.fingerprint(Data([0, 0, 0, 255])))
        XCTAssertNotEqual(TilePicture.fingerprint(a), TilePicture.fingerprint(b))
    }

    func testPointerZone() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let lane = CGRect(x: 0, y: 25, width: 204, height: 800)
        func zone(_ x: CGFloat, _ y: CGFloat) -> StripVisibility.PointerZone {
            StripVisibility.zone(CGPoint(x: x, y: y), lane: lane, edge: .left, screen: screen)
        }
        XCTAssertEqual(zone(0, 300), .edge)
        XCTAssertEqual(zone(100, 300), .lane)
        XCTAssertEqual(zone(500, 300), .outside)
        // Another display to the left isn't the strip's edge.
        XCTAssertEqual(zone(-400, 300), .outside)
        // A top strip sits under the menu bar; pushing to the very top still counts.
        XCTAssertEqual(StripVisibility.zone(CGPoint(x: 700, y: 0), lane: CGRect(x: 0, y: 25, width: 1440, height: 143),
                                            edge: .top, screen: screen), .edge)
    }
}
