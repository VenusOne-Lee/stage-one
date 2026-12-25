import XCTest
@testable import StageOneCore

/// New windows find their own stage, and closed apps leave no empty groups behind.
final class DeskPlacementTests: XCTestCase {
    private let apps: [UInt32: String] = [1: "dia", 2: "dia", 3: "mail", 4: "calc", 5: "dia", 6: "notes", 7: "mail"]
    private let names = ["dia": "Dia", "mail": "Mail", "calc": "Calculator", "notes": "Notes"]

    private func desk() -> (Desk, StageGroup, StageGroup, StageGroup) {
        var d = Desk()
        let web = d.addGroup(named: "Dia", windowIDs: [1, 2])
        let mail = d.addGroup(named: "Mail", windowIDs: [3])
        let calc = d.addGroup(named: "Calculator", windowIDs: [4])
        d.activeID = web.id
        return (d, web, mail, calc)
    }

    func testGroupGoesAwayWhenItsLastWindowCloses() {
        var (d, _, _, calc) = desk()
        d.sync(liveWindowIDs: [1, 2, 3], apps: apps, names: names)
        XCTAssertNil(d.groups.first { $0.id == calc.id })
        XCTAssertEqual(d.groups.map(\.name), ["Dia", "Mail"])
    }

    func testActiveGroupStaysWhenEmptied() {
        var (d, web, _, _) = desk()
        d.sync(liveWindowIDs: [3, 4], apps: apps, names: names)
        XCTAssertEqual(d.activeID, web.id)
        XCTAssertEqual(d.active?.windowIDs, [])
    }

    func testEmptyGroupMadeByHandIsKept() {
        var (d, _, _, _) = desk()
        let fresh = d.addGroup(named: "New group")
        d.sync(liveWindowIDs: [1, 2, 3, 4], apps: apps, names: names)
        XCTAssertNotNil(d.groups.first { $0.id == fresh.id })
    }

    func testNewWindowOfAppOnStageJoinsStage() {
        var (d, web, _, _) = desk()
        let switchTo = d.sync(liveWindowIDs: [5, 1, 2, 3, 4], apps: apps, names: names, frontApp: "dia")
        XCTAssertNil(switchTo)
        XCTAssertEqual(d.groups.first { $0.id == web.id }?.windowIDs, [5, 1, 2])
    }

    func testOpeningAnotherAppGivesItItsOwnStage() {
        var (d, web, _, _) = desk()
        let switchTo = d.sync(liveWindowIDs: [6, 1, 2, 3, 4], apps: apps, names: names, frontApp: "notes")
        let notes = d.groups.last
        XCTAssertEqual(notes?.name, "Notes")
        XCTAssertEqual(notes?.windowIDs, [6])
        XCTAssertEqual(switchTo, notes?.id)
        XCTAssertEqual(d.activeID, web.id, "the caller switches, with the motion")
        XCTAssertEqual(d.groups.first { $0.id == web.id }?.windowIDs, [1, 2])
    }

    func testNewWindowOfAppInTheStripJoinsItsGroup() {
        var (d, _, mail, _) = desk()
        let switchTo = d.sync(liveWindowIDs: [7, 1, 2, 3, 4], apps: apps, names: names, frontApp: "mail")
        XCTAssertEqual(switchTo, mail.id)
        XCTAssertEqual(d.groups.first { $0.id == mail.id }?.windowIDs, [7, 3])
    }

    func testBackgroundAppWindowStaysOnStage() {
        var (d, web, _, _) = desk()
        let switchTo = d.sync(liveWindowIDs: [6, 1, 2, 3, 4], apps: apps, names: names, frontApp: "dia")
        XCTAssertNil(switchTo)
        XCTAssertEqual(d.groups.first { $0.id == web.id }?.windowIDs, [6, 1, 2])
        XCTAssertEqual(d.groups.count, 3)
    }

    func testEmptiedStageTakesTheNextApp() {
        var (d, web, _, _) = desk()
        d.sync(liveWindowIDs: [3, 4], apps: apps, names: names)
        let switchTo = d.sync(liveWindowIDs: [6, 3, 4], apps: apps, names: names, frontApp: "notes")
        XCTAssertNil(switchTo)
        XCTAssertEqual(d.active?.windowIDs, [6])
        XCTAssertEqual(d.active?.id, web.id)
        XCTAssertEqual(d.active?.name, "Notes", "the stage was named after an app that's gone")
    }

    func testDropEmptyGroupsKeepsTheStage() {
        var d = Desk()
        let a = d.addGroup(named: "A")
        d.addGroup(named: "B")
        d.addGroup(named: "C", windowIDs: [1])
        d.dropEmptyGroups()
        XCTAssertEqual(d.groups.map(\.name), ["A", "C"])
        XCTAssertEqual(d.activeID, a.id)
    }

    // MARK: SO-154

    func testInThisStageKeepsANewAppOnStage() {
        var (d, web, _, _) = desk()
        let switchTo = d.sync(liveWindowIDs: [6, 1, 2, 3, 4], apps: apps, names: names, frontApp: "notes", placement: .currentStage)
        XCTAssertNil(switchTo)
        XCTAssertEqual(d.groups.first { $0.id == web.id }?.windowIDs, [6, 1, 2])
    }

    func testInThisStageAlsoTakesAWindowOfAnAppInTheStrip() {
        var (d, web, mail, _) = desk()
        let switchTo = d.sync(liveWindowIDs: [7, 1, 2, 3, 4], apps: apps, names: names, frontApp: "mail", placement: .currentStage)
        XCTAssertNil(switchTo)
        XCTAssertEqual(d.groups.first { $0.id == web.id }?.windowIDs, [7, 1, 2])
        XCTAssertEqual(d.groups.first { $0.id == mail.id }?.windowIDs, [3])
    }

    func testAppOnStageStaysThereWhenAnotherGroupHoldsItToo() {
        var (d, web, mail, _) = desk()
        d.move(windowID: 2, to: mail.id)
        let switchTo = d.sync(liveWindowIDs: [5, 1, 2, 3, 4], apps: apps, names: names, frontApp: "dia")
        XCTAssertNil(switchTo)
        XCTAssertEqual(d.groups.first { $0.id == web.id }?.windowIDs, [5, 1])
    }

    func testGroupNamedAfterTheAppWinsOverOthersHoldingIt() {
        var d = Desk()
        d.addGroup(named: "Calculator", windowIDs: [4])
        d.addGroup(named: "Research", windowIDs: [1])
        let web = d.addGroup(named: "Dia", windowIDs: [2])
        let switchTo = d.sync(liveWindowIDs: [5, 1, 2, 4], apps: apps, names: names, frontApp: "dia")
        XCTAssertEqual(switchTo, web.id)
    }

    func testTwoWindowsOfANewAppShareOneGroupFrontFirst() {
        var (d, _, _, _) = desk()
        let all = apps.merging([8: "notes"]) { a, _ in a }
        let switchTo = d.sync(liveWindowIDs: [6, 8, 1, 2, 3, 4], apps: all, names: names, frontApp: "notes")
        XCTAssertEqual(d.groups.count, 4)
        XCTAssertEqual(d.groups.first { $0.id == switchTo }?.windowIDs, [6, 8])
    }

    func testGroupIsRenamedWhenTheAppItIsNamedAfterCloses() {
        var d = Desk()
        d.addGroup(named: "Mail", windowIDs: [3, 6])
        d.addGroup(named: "Research", windowIDs: [1, 4])
        d.sync(liveWindowIDs: [6, 4], apps: apps, names: names)
        XCTAssertEqual(d.groups.map(\.name), ["Notes", "Research"], "a name the user chose stays")
    }

    func testGroupKeepsItsNameWhileItsAppHasAWindow() {
        var d = Desk()
        d.addGroup(named: "Mail", windowIDs: [3, 7, 6])
        d.sync(liveWindowIDs: [7, 6], apps: apps, names: names)
        XCTAssertEqual(d.groups.first?.name, "Mail")
    }

    func testRefilledStageKeepsANameTheUserChose() {
        var d = Desk()
        d.addGroup(named: "Research", windowIDs: [1])
        d.sync(liveWindowIDs: [], apps: apps, names: names)
        d.sync(liveWindowIDs: [6], apps: apps, names: names, frontApp: "notes")
        XCTAssertEqual(d.active?.name, "Research")
        XCTAssertEqual(d.active?.windowIDs, [6])
    }

    func testEmptiedStageGoesAwayOnceItLeavesTheStage() {
        var (d, web, mail, _) = desk()
        d.sync(liveWindowIDs: [3, 4], apps: apps, names: names)
        d.activeID = mail.id
        d.sync(liveWindowIDs: [3, 4], apps: apps, names: names)
        XCTAssertNil(d.groups.first { $0.id == web.id })
    }

    func testMovingToAMissingGroupKeepsTheWindow() {
        var (d, web, _, _) = desk()
        d.move(windowID: 1, to: UUID())
        XCTAssertEqual(d.group(containing: 1)?.id, web.id)
    }

    func testRemovingTheActiveGroupKeepsItsWindowsOnStage() {
        var (d, web, mail, _) = desk()
        d.remove(web.id)
        XCTAssertEqual(d.activeID, mail.id)
        XCTAssertEqual(d.active?.windowIDs, [1, 2, 3])
    }

    func testRemovingTheActiveGroupIntoATargetPutsTheTargetOnStage() {
        var (d, web, _, calc) = desk()
        d.remove(web.id, mergingInto: calc.id)
        XCTAssertEqual(d.activeID, calc.id)
        XCTAssertEqual(d.active?.windowIDs, [1, 2, 4])
    }

    func testRemovingAStripGroupJoinsTheStage() {
        var (d, web, mail, _) = desk()
        d.remove(mail.id)
        XCTAssertEqual(d.activeID, web.id)
        XCTAssertEqual(d.active?.windowIDs, [1, 2, 3])
    }

    func testTheLastGroupCannotBeRemoved() {
        var d = Desk()
        let only = d.addGroup(named: "Mail", windowIDs: [3])
        d.remove(only.id, mergingInto: only.id)
        XCTAssertEqual(d.active?.windowIDs, [3])
    }

    func testDeskSavedByAnOlderVersionStillLoads() throws {
        let json = """
        {"groups":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Mail","color":"#ef6f2e","layout":"free","windowIDs":[3]}],
         "activeID":"6F9619FF-8B86-D011-B42D-00C04FC964FF"}
        """
        let d = try JSONDecoder().decode(Desk.self, from: Data(json.utf8))
        XCTAssertEqual(d.active?.windowIDs, [3])
    }
}

/// SO-154: which new windows count as opened by the user.
final class WindowArrivalsTests: XCTestCase {
    private let names = ["dia": "Dia", "mail": "Mail", "notes": "Notes", "chat": "Chat"]
    private let start = Date(timeIntervalSinceReferenceDate: 1_000_000)

    /// Dia on stage (1), Mail in the strip (3), and Stage One running for a while.
    private func ready() -> (Desk, WindowArrivals) {
        var d = Desk()
        d.addGroup(named: "Dia", windowIDs: [1])
        d.addGroup(named: "Mail", windowIDs: [3])
        var a = WindowArrivals(startedAt: start, loggedInAt: nil)
        _ = scan(&a, &d, [1: "dia", 3: "mail"], front: "dia", at: 0)
        return (d, a)
    }

    private func scan(_ a: inout WindowArrivals, _ d: inout Desk, _ apps: [UInt32: String], alive: Set<UInt32> = [],
                      front: String?, placement: NewAppPlacement = .ownStage, moment: WindowArrivals.Moment = .normal,
                      spaceChanged: Bool = false, at seconds: TimeInterval) -> UUID? {
        a.sync(&d, live: apps.keys.sorted(by: >), alive: alive, apps: apps, names: names, front: front, placement: placement,
               moment: moment, spaceChanged: spaceChanged, now: start.addingTimeInterval(seconds))
    }

    func testAppActivatedBeforeTheScan() {
        var (d, a) = ready()
        let target = scan(&a, &d, [1: "dia", 3: "mail", 6: "notes"], front: "notes", at: 20)
        XCTAssertEqual(d.groups.first { $0.id == target }?.windowIDs, [6])
    }

    func testAppActivatedJustAfterTheScan() {
        var (d, a) = ready()
        let apps: [UInt32: String] = [1: "dia", 3: "mail", 6: "notes"]
        a.launched("notes", at: start.addingTimeInterval(20))
        XCTAssertNil(scan(&a, &d, apps, front: "dia", at: 20.1))
        XCTAssertEqual(d.active?.windowIDs, [6, 1], "visible while we wait")
        let target = scan(&a, &d, apps, front: "notes", at: 22)
        XCTAssertEqual(d.groups.first { $0.id == target }?.name, "Notes")
        XCTAssertEqual(d.active?.windowIDs, [1])
        XCTAssertFalse(a.isWaiting)
    }

    func testAppInTheStripActivatedJustAfterTheScan() {
        var (d, a) = ready()
        let apps: [UInt32: String] = [1: "dia", 3: "mail", 7: "mail"]
        XCTAssertNil(scan(&a, &d, apps, front: "dia", at: 20))
        let target = scan(&a, &d, apps, front: "mail", at: 20.3)
        XCTAssertEqual(d.groups.first { $0.id == target }?.windowIDs, [7, 3])
    }

    func testBackgroundLaunchNeverTakesTheStage() {
        var (d, a) = ready()
        let apps: [UInt32: String] = [1: "dia", 3: "mail", 9: "chat"]
        a.launched("chat", at: start.addingTimeInterval(20))
        for t in [20.1, 21, 22, 30] { XCTAssertNil(scan(&a, &d, apps, front: "dia", at: t)) }
        XCTAssertEqual(d.active?.windowIDs, [9, 1])
    }

    func testClickingABackgroundWindowLaterLeavesItOnStage() {
        var (d, a) = ready()
        let apps: [UInt32: String] = [1: "dia", 3: "mail", 9: "chat"]
        XCTAssertNil(scan(&a, &d, apps, front: "dia", at: 20))
        XCTAssertNil(scan(&a, &d, apps, front: "chat", at: 22))
        XCTAssertEqual(d.active?.windowIDs, [9, 1])
    }

    func testInThisStageNeverMovesTheWindowLater() {
        var (d, a) = ready()
        let apps: [UInt32: String] = [1: "dia", 3: "mail", 6: "notes"]
        XCTAssertNil(scan(&a, &d, apps, front: "dia", placement: .currentStage, at: 20))
        XCTAssertNil(scan(&a, &d, apps, front: "notes", placement: .currentStage, at: 20.2))
        XCTAssertEqual(d.active?.windowIDs, [6, 1])
        XCTAssertFalse(a.isWaiting)
    }

    func testAppOpenedDuringASwitchGetsItsStageAfterwards() {
        var (d, a) = ready()
        let apps: [UInt32: String] = [1: "dia", 3: "mail", 6: "notes"]
        XCTAssertNil(scan(&a, &d, apps, front: "notes", moment: .switching, at: 20))
        XCTAssertTrue(a.isWaiting)
        XCTAssertNotNil(scan(&a, &d, apps, front: "notes", at: 20.6))
        XCTAssertEqual(d.active?.windowIDs, [1])
    }

    func testRestoringASceneOpensNoStages() {
        var (d, a) = ready()
        let apps: [UInt32: String] = [1: "dia", 3: "mail", 6: "notes"]
        XCTAssertNil(scan(&a, &d, apps, front: "notes", moment: .restoring, at: 20))
        XCTAssertNil(scan(&a, &d, apps, front: "notes", at: 20.5))
        XCTAssertEqual(d.groups.count, 2)
    }

    func testLoginItemsDoNotSwitchTheStage() {
        var d = Desk()
        d.addGroup(named: "Dia", windowIDs: [1])
        var a = WindowArrivals(startedAt: start, loggedInAt: start.addingTimeInterval(-5))
        var apps: [UInt32: String] = [1: "dia"]
        for (i, app) in ["mail", "notes", "chat"].enumerated() {
            apps[UInt32(10 + i)] = app
            a.launched(app, at: start.addingTimeInterval(Double(i) * 10))
            XCTAssertNil(scan(&a, &d, apps, front: app, at: Double(i) * 10 + 5))
        }
        XCTAssertEqual(d.groups.count, 1)
        apps[20] = "calc"
        XCTAssertNotNil(scan(&a, &d, apps, front: "calc", at: 60), "back to normal a minute after login")
    }

    func testWindowsOfAnotherSpaceAreNotOpened() {
        var (d, a) = ready()
        _ = scan(&a, &d, [1: "dia", 3: "mail"], alive: [6], front: "dia", at: 10)
        XCTAssertNil(scan(&a, &d, [1: "dia", 3: "mail", 6: "notes"], front: "notes", spaceChanged: true, at: 20))
        XCTAssertEqual(d.active?.windowIDs, [6, 1])
        XCTAssertFalse(a.isWaiting)
    }

    func testMinimisedWindowStillPutsItsAppOnStage() {
        var (d, a) = ready()
        // Window 1 is minimised: it exists, but its app isn't reported any more.
        XCTAssertNil(scan(&a, &d, [3: "mail", 5: "dia"], alive: [1], front: "dia", at: 20))
        XCTAssertEqual(d.active?.windowIDs, [5, 1])
    }

    func testClosingAnAppRenamesItsGroup() {
        var (d, a) = ready()
        XCTAssertNil(scan(&a, &d, [1: "dia", 3: "mail", 9: "chat"], front: "dia", at: 20))
        XCTAssertNil(scan(&a, &d, [3: "mail", 9: "chat"], front: "chat", at: 30))
        XCTAssertEqual(d.active?.name, "Chat")
    }
}
