import XCTest
@testable import StageOneCore

/// SO-152: which windows are managed, and which are closed.
final class WindowClassifierTests: XCTestCase {
    private let nowhere: Set<UInt64> = []

    private func window(_ subrole: String?, role: String? = "AXWindow", size: CGSize = CGSize(width: 800, height: 600),
                        layer: Int = 0, modal: Bool = false, titleBar: Bool = false) -> WindowClassifier.Traits {
        .init(role: role, subrole: subrole, size: size, layer: layer, isModal: modal,
              hasCloseButton: titleBar, hasResizeControls: titleBar)
    }

    func testStandardWindows() {
        XCTAssertTrue(WindowClassifier.manages(window("AXStandardWindow")))
        XCTAssertFalse(WindowClassifier.manages(window("AXStandardWindow", size: CGSize(width: 10, height: 10))))
    }

    func testDialogsPanelsAndSheetsAreLeftAlone() {
        for s in ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow"] {
            XCTAssertFalse(WindowClassifier.manages(window(s, titleBar: true)), s)
        }
        XCTAssertFalse(WindowClassifier.manages(window(nil, role: "AXSheet", titleBar: true)))
        XCTAssertFalse(WindowClassifier.manages(window("AXStandardWindow", role: nil)))
    }

    func testPictureInPictureIsLeftAlone() {
        XCTAssertFalse(WindowClassifier.manages(window("AXStandardWindow", layer: 3, titleBar: true)))
    }

    func testUnknownSubroleNeedsATitleBar() {
        for s in [nil, "", "AXUnknown"] as [String?] {
            XCTAssertTrue(WindowClassifier.manages(window(s, titleBar: true)))
            XCTAssertFalse(WindowClassifier.manages(window(s)), "tooltips and overlays")
            XCTAssertFalse(WindowClassifier.manages(window(s, modal: true, titleBar: true)))
        }
    }

    func testManagedWindowsStayManaged() {
        XCTAssertTrue(WindowClassifier.manages(window("AXDialog"), alreadyManaged: true), "subrole while minimised")
        XCTAssertTrue(WindowClassifier.manages(window("AXStandardWindow", layer: 3), alreadyManaged: true))
        XCTAssertFalse(WindowClassifier.manages(window(nil, role: "AXSheet"), alreadyManaged: true))
    }

    func testClosedWindowKeptInMemory() {
        XCTAssertEqual(WindowPresence.closed(missing: [1, 2], appReportsWindows: false, appHidden: false, spaces: { _ in nowhere }), [1, 2])
    }

    func testMissingWindowsThatAreNotClosed() {
        func closed(reports: Bool = false, hidden: Bool = false, _ spaces: @escaping (UInt32) -> Set<UInt64>?) -> Set<UInt32> {
            WindowPresence.closed(missing: [1, 2], appReportsWindows: reports, appHidden: hidden, spaces: spaces)
        }
        XCTAssertEqual(closed { $0 == 1 ? [7] : self.nowhere }, [], "another Space")
        XCTAssertEqual(closed(reports: true) { _ in self.nowhere }, [], "background tab")
        XCTAssertEqual(closed(hidden: true) { _ in self.nowhere }, [], "hidden app")
        XCTAssertEqual(closed { _ in nil }, [], "macOS can't say")
    }

    func testMinimisedWindowComesBackToItsGroup() {
        var d = Desk()
        let work = d.addGroup(named: "Work", windowIDs: [1, 2])
        d.addGroup(named: "Mail", windowIDs: [3])
        d.activeID = d.groups.last?.id
        let apps: [UInt32: String] = [1: "a", 2: "a", 3: "b"]
        d.sync(liveWindowIDs: [2, 3], aliveIDs: [1, 2, 3], apps: apps, frontApp: "a")
        d.sync(liveWindowIDs: [1, 2, 3], aliveIDs: [1, 2, 3], apps: apps, frontApp: "a")
        XCTAssertEqual(d.groups.first { $0.id == work.id }?.windowIDs, [1, 2])
    }
}
