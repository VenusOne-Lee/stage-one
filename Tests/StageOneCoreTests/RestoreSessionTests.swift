import XCTest
@testable import StageOneCore

/// SO-150: a restore stays open while apps reopen, and never costs the user their last session.
final class RestoreSessionTests: XCTestCase {
    private func saved(_ app: String, _ title: String, doc: String? = nil) -> StageScene.Window {
        .init(bundleId: app, title: title, document: doc, frame: [0, 0, 800, 600])
    }

    private func live(_ id: UInt32, _ app: String, _ title: String, doc: String? = nil,
                      in group: UUID? = nil) -> RestoreSession.Live {
        .init(WindowSnapshot(windowID: id, pid: 1, bundleID: app, appName: app, title: title, document: doc,
                             frame: CGRect(x: 40, y: 40, width: 800, height: 600), displayID: "d"), groupID: group)
    }

    private func scene(_ groups: [[StageScene.Window]]) -> StageScene {
        StageScene(name: "Last session", displays: [], groups: groups.enumerated().map {
            .init(name: "G\($0.offset)", color: "#ef6f2e", display: nil, layout: .free, windows: $0.element)
        }, active: 0)
    }

    private func session(_ groups: [[StageScene.Window]]) -> RestoreSession {
        RestoreSession(scene: scene(groups), now: 0)
    }

    // MARK: Matching as windows appear

    func testNothingOpenYetKeepsEverythingPending() {
        var s = session([[saved("mail", "Inbox")], [saved("notes", "Ideas")]])
        XCTAssertEqual(s.step(live: [], now: 1), [])
        XCTAssertEqual(s.pending.count, 2)
        XCTAssertFalse(s.isOver(now: 1))
    }

    func testWindowsArePlacedOneByOneAsAppsReopen() {
        var s = session([[saved("mail", "Inbox")], [saved("notes", "Ideas")]])
        let first = s.step(live: [live(1, "notes", "Ideas")], now: 5)
        XCTAssertEqual(first.map(\.windowID), [1])
        XCTAssertEqual(first.first?.saved.group, 1)
        XCTAssertEqual(first.first?.isNew, true)
        let second = s.step(live: [live(1, "notes", "Ideas"), live(2, "mail", "Inbox")], now: 100)
        XCTAssertEqual(second.map(\.windowID), [2], "a placed window is never placed again")
        XCTAssertTrue(s.isOver(now: 100))
    }

    func testBrowserTitlesThatSettleLateAreNotGuessed() {
        var s = session([[saved("chrome", "Inbox - Google Chrome")], [saved("chrome", "Roadmap - Google Chrome")]])
        let loading = [live(1, "chrome", "New Tab - Google Chrome"), live(2, "chrome", "New Tab - Google Chrome")]
        XCTAssertEqual(s.step(live: loading, now: 0), [])
        XCTAssertEqual(s.step(live: loading, now: 3), [])
        let loaded = [live(1, "chrome", "Roadmap - Google Chrome"), live(2, "chrome", "Inbox - Google Chrome")]
        let placed = s.step(live: loaded, now: 4)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: placed.map { ($0.windowID, $0.saved.group) }), [1: 1, 2: 0])
        XCTAssertEqual(placed.map(\.isNew), [false, false])
    }

    func testChangedTitlesMatchOnceSettledWhenTheCountFits() {
        var s = session([[saved("term", "zsh one")], [saved("term", "vim two")]])
        let windows = [live(1, "term", "alpha"), live(2, "term", "beta")]
        XCTAssertEqual(s.step(live: windows, now: 0), [])
        XCTAssertEqual(s.step(live: windows, now: RestoreSession.settle - 1), [])
        XCTAssertEqual(s.step(live: windows, now: RestoreSession.settle).count, 2)
    }

    func testAnUnrelatedWindowIsNotGuessedWhenOthersAreStillMissing() {
        var s = session([[saved("finder", "Projects")], [saved("finder", "Invoices")]])
        let other = [live(1, "finder", "Music")]
        _ = s.step(live: other, now: 0)
        XCTAssertEqual(s.step(live: other, now: 60), [])
        XCTAssertEqual(s.pending.count, 2)
    }

    func testRestlessTitlesAreTakenAfterAWhile() {
        var s = session([[saved("term", "zsh one")], [saved("term", "vim two")]])
        var placed = 0
        for t in 0...Int(RestoreSession.maxSettle) {
            placed += s.step(live: [live(1, "term", "tick \(t)"), live(2, "term", "tock \(t)")], now: Double(t)).count
            if t < Int(RestoreSession.maxSettle) { XCTAssertEqual(placed, 0) }
        }
        XCTAssertEqual(placed, 2)
    }

    func testTheOnlyWindowOfAnAppMatchesWhateverItsTitle() {
        var s = session([[saved("slack", "general")]])
        XCTAssertEqual(s.step(live: [live(1, "slack", "Loading")], now: 0).map(\.windowID), [1])
    }

    func testDocumentsMatchAtOnce() {
        var s = session([[saved("edit", "a", doc: "file:///a"), saved("edit", "b", doc: "file:///b")]])
        let placed = s.step(live: [live(1, "edit", "Untitled", doc: "file:///b")], now: 0)
        XCTAssertEqual(placed.first?.saved.window.document, "file:///b")
    }

    // MARK: Staying out of the user's way

    func testWindowTheUserMovedIsAccountedForButLeftAlone() {
        var s = session([[saved("notes", "Ideas"), saved("notes", "Recipes")]])
        _ = s.step(live: [live(1, "notes", "Loading")], now: 0)
        s.userMoved(1)
        XCTAssertEqual(s.step(live: [live(1, "notes", "Ideas")], now: 1), [])
        XCTAssertEqual(s.pending.map(\.window.title), ["Recipes"])
    }

    func testWindowTheUserRegroupedIsLeftAlone() {
        let stage = UUID(), picked = UUID()
        var s = session([[saved("notes", "Ideas"), saved("notes", "Recipes")]])
        _ = s.step(live: [live(1, "notes", "Loading")], now: 0)
        _ = s.step(live: [live(1, "notes", "Loading", in: stage)], now: 1)
        _ = s.step(live: [live(1, "notes", "Loading", in: picked)], now: 2)
        XCTAssertEqual(s.step(live: [live(1, "notes", "Ideas", in: picked)], now: 3), [])
        XCTAssertEqual(s.pending.count, 1)
    }

    func testWindowInUseWaitsUntilTheUserMovesOn() {
        var s = session([[saved("notes", "Ideas"), saved("notes", "Recipes")]])
        _ = s.step(live: [live(1, "notes", "Loading")], inUse: 1, now: 0)
        XCTAssertEqual(s.step(live: [live(1, "notes", "Ideas")], inUse: 1, now: 1), [])
        XCTAssertEqual(s.pending.count, 2)
        XCTAssertEqual(s.step(live: [live(1, "notes", "Ideas")], now: 2).map(\.windowID), [1])
    }

    func testWindowTheUserJustOpenedIsPlacedRightAway() {
        var s = session([[saved("mail", "Inbox")]])
        XCTAssertEqual(s.step(live: [live(1, "mail", "Inbox")], inUse: 1, now: 50).first?.isNew, true)
    }

    // MARK: When to stop

    func testGivesUpAfterTheLastProgress() {
        var s = session([[saved("mail", "Inbox")], [saved("xcode", "App")]])
        XCTAssertFalse(s.isOver(now: RestoreSession.idleLimit - 1))
        _ = s.step(live: [live(1, "mail", "Inbox")], now: 170)
        XCTAssertFalse(s.isOver(now: 170 + RestoreSession.idleLimit - 1))
        XCTAssertTrue(s.isOver(now: 170 + RestoreSession.idleLimit))
    }

    func testLaunchOfAMissingAppBuysTimeButAnotherAppDoesNot() {
        var s = session([[saved("xcode", "App")]])
        s.appLaunched("calc", now: 100)
        XCTAssertTrue(s.isOver(now: RestoreSession.idleLimit))
        s.appLaunched("xcode", now: 170)
        XCTAssertFalse(s.isOver(now: RestoreSession.idleLimit))
    }

    func testNeverOutlivesTheHardLimit() {
        var s = session([[saved("xcode", "App")]])
        s.appLaunched("xcode", now: RestoreSession.hardLimit - 1)
        XCTAssertTrue(s.isOver(now: RestoreSession.hardLimit))
    }

    // MARK: Relaunched apps

    func testMissingWindowsOnlyAndPlacedWindowsIgnored() {
        let doc = saved("edit", "Budget"), open = saved("edit", "Budget old")
        let sc = scene([[open, doc]])
        var s = RestoreSession(scene: sc, missing: [(group: 0, window: doc)], ignoring: [1], now: 0)
        XCTAssertEqual(s.pending.map(\.order), [1])
        XCTAssertEqual(s.step(live: [live(1, "edit", "Budget old")], now: 30), [],
                       "a window that was already open doesn't stand in for the one being opened")
        XCTAssertEqual(s.step(live: [live(1, "edit", "Budget old"), live(2, "edit", "Budget")], now: 31).map(\.windowID), [2])
    }

    // MARK: Picking up an interrupted restore

    func testAdoptKeepsWindowsThatAreHomeAndWaitsForTheRest() {
        let g0 = UUID(), stage = UUID()
        var s = session([[saved("mail", "Inbox")], [saved("notes", "Ideas")], [saved("xcode", "App")]])
        let windows = [live(1, "mail", "Inbox", in: g0), live(2, "notes", "Ideas", in: stage)]
        s.adopt(live: windows, groupNames: [g0: "G0", stage: "Desk"])
        XCTAssertEqual(s.pending.map(\.window.bundleId), ["notes", "xcode"])
        XCTAssertEqual(s.step(live: windows, now: 0).map(\.windowID), [2])
    }

    // MARK: Stacking order

    func testWindowsKeepTheirStackingOrderWhateverOrderTheyArriveIn() {
        var s = session([[saved("a", "one"), saved("b", "two"), saved("c", "three")]])
        var desk = Desk(groups: [StageGroup(name: "G0")])
        let id = desk.groups[0].id
        var open: [RestoreSession.Live] = []
        for (n, w) in [("c", "three"), ("a", "one"), ("b", "two")].enumerated() {
            open.append(live(UInt32(n + 1), w.0, w.1))
            for p in s.step(live: open, now: Double(n)) { s.insert(p, into: id, of: &desk) }
        }
        XCTAssertEqual(desk.groups[0].windowIDs, [2, 3, 1])
    }

    func testInsertMovesTheWindowOutOfItsOldGroup() {
        var s = session([[saved("a", "one")], [saved("b", "two")]])
        var desk = Desk(groups: [StageGroup(name: "G0", windowIDs: [9, 7]), StageGroup(name: "G1")])
        for p in s.step(live: [live(9, "b", "two")], now: 0) { s.insert(p, into: desk.groups[1].id, of: &desk) }
        XCTAssertEqual(desk.groups.map(\.windowIDs), [[7], [9]])
    }
}

final class AutosaveHoldTests: XCTestCase {
    func testSavingIsAllowedByDefault() {
        XCTAssertEqual(AutosaveHold().remaining(now: 0), 0)
    }

    func testQuittingAppsPushTheNextSaveBack() {
        var h = AutosaveHold()
        h.appQuit(now: 100)
        XCTAssertEqual(h.remaining(now: 100), AutosaveHold.afterQuit)
        h.appQuit(now: 110)
        XCTAssertEqual(h.remaining(now: 125), 5)
        XCTAssertEqual(h.remaining(now: 130), 0)
    }

    func testLogoutHoldsThroughSlowQuits() {
        var h = AutosaveHold()
        h.powerOff(now: 0)
        h.appQuit(now: 300)
        XCTAssertGreaterThan(h.remaining(now: 800), 0)
        XCTAssertEqual(h.remaining(now: 300 + AutosaveHold.afterPowerOff), 0)
    }

    func testACancelledLogoutGoesBackToNormal() {
        var h = AutosaveHold()
        h.powerOff(now: 0)
        h.appQuit(now: 2000)
        XCTAssertEqual(h.remaining(now: 2000), AutosaveHold.afterQuit)
    }
}
