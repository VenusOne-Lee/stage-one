import XCTest
@testable import StageOneCore

/// SO-160: apps put together by the user stay together.
final class AppGroupingTests: XCTestCase {
    private let apps: [UInt32: String] = [1: "dia", 2: "dia", 3: "mail", 4: "calc", 5: "dia", 6: "notes", 7: "mail"]
    private let names = ["dia": "Dia", "mail": "Mail", "calc": "Calculator", "notes": "Notes"]

    /// Dia on stage (1, 2), Mail (3), Calculator (4).
    private func desk() -> Desk {
        var d = Desk()
        d.addGroup(named: "Dia", windowIDs: [1, 2])
        d.addGroup(named: "Mail", windowIDs: [3])
        d.addGroup(named: "Calculator", windowIDs: [4])
        return d
    }

    private func group(_ d: Desk, _ name: String) -> StageGroup? { d.groups.first { $0.name == name } }

    /// "Work" with Mail and Calculator, in the strip.
    private func work() throws -> (Desk, UUID) {
        var d = desk()
        let id = try XCTUnwrap(d.setApps(["mail", "calc"], name: "Work", apps: apps, names: names))
        return (d, id)
    }

    func testGroupingTakesEveryWindowOfTheApps() throws {
        var d = desk()
        let id = try XCTUnwrap(d.setApps(["mail", "dia"], apps: apps, names: names))
        let g = try XCTUnwrap(d.groups.first { $0.id == id })
        XCTAssertEqual(g.name, "Mail + Dia")
        XCTAssertEqual(Set(g.windowIDs), [1, 2, 3])
        XCTAssertEqual(g.apps, ["mail", "dia"])
        XCTAssertNil(group(d, "Mail"), "nothing is left of it")
        XCTAssertNotNil(group(d, "Dia"), "the stage stays until the caller switches")
        d.activeID = id
        d.sync(liveWindowIDs: [1, 2, 3, 4], apps: apps, names: names)
        XCTAssertEqual(d.groups.map(\.name), ["Calculator", "Mail + Dia"])
    }

    func testSuggestedNames() {
        XCTAssertEqual(Desk.suggestedName(for: ["Mail"]), "Mail")
        XCTAssertEqual(Desk.suggestedName(for: ["A", "B", "C"]), "A + B + C")
        XCTAssertEqual(Desk.suggestedName(for: ["A", "B", "C", "D"]), "A + B + 2 more")
    }

    func testReopenedAppGoesBackToItsGroup() throws {
        for placement in NewAppPlacement.allCases {
            var (d, id) = try work()
            d.sync(liveWindowIDs: [1, 2, 4], apps: apps, names: names)
            XCTAssertEqual(group(d, "Work")?.windowIDs, [4])
            let target = d.sync(liveWindowIDs: [7, 1, 2, 4], apps: apps, names: names, frontApp: "mail", placement: placement)
            XCTAssertEqual(target, id, "\(placement)")
            XCTAssertEqual(group(d, "Work")?.windowIDs, [7, 4])
        }
    }

    func testGroupSurvivesAllItsAppsQuitting() throws {
        var (d, id) = try work()
        d.sync(liveWindowIDs: [1, 2], apps: apps, names: names)
        d.dropEmptyGroups()
        XCTAssertEqual(group(d, "Work")?.windowIDs, [])
        XCTAssertEqual(d.sync(liveWindowIDs: [3, 1, 2], apps: apps, names: names, frontApp: "mail"), id)
        XCTAssertEqual(group(d, "Work")?.windowIDs, [3])
    }

    func testAnotherAppDoesNotTakeOverAnEmptyKeptStage() throws {
        var (d, id) = try work()
        d.activeID = id
        d.sync(liveWindowIDs: [1, 2], apps: apps, names: names)
        let target = d.sync(liveWindowIDs: [6, 1, 2], apps: apps, names: names, frontApp: "notes")
        XCTAssertEqual(d.groups.first { $0.id == target }?.name, "Notes")
        XCTAssertEqual(group(d, "Work")?.windowIDs, [])
    }

    func testMovingAWindowInMakesTheGroupRememberBoth() {
        var d = desk()
        let mail = group(d, "Mail")!.id
        d.gather([4], into: mail, apps: apps)
        XCTAssertEqual(group(d, "Mail")?.apps, ["calc", "mail"])
        XCTAssertNil(group(d, "Calculator"), "an emptied group leaves no tile behind")
        // Two windows of one app are not a kept group.
        let web = d.addGroup(named: "Web").id
        d.gather([1], into: web, apps: apps)
        XCTAssertEqual(group(d, "Web")?.isKept, false)
    }

    func testMovingAnAppOutForgetsIt() throws {
        var (d, _) = try work()
        let web = group(d, "Dia")!.id
        d.gather([3], into: web, apps: apps)
        XCTAssertEqual(group(d, "Work")?.isKept, false)
        XCTAssertEqual(group(d, "Dia")?.keeps("mail"), true)
    }

    func testChangingAGroupsApps() throws {
        var (d, id) = try work()
        d.setApps(["mail", "dia"], name: "Work", of: id, apps: apps, names: names)
        XCTAssertEqual(Set(group(d, "Work")?.windowIDs ?? []), [1, 2, 3])
        XCTAssertEqual(group(d, "Work")?.apps, ["mail", "dia"])
        XCTAssertEqual(group(d, "Calculator")?.windowIDs, [4], "an app taken out gets its own group")
        XCTAssertEqual(Set(d.groups.flatMap(\.windowIDs)), [1, 2, 3, 4])
    }

    func testCombine() throws {
        var (d, id) = try work()
        let web = group(d, "Dia")!.id
        d.combine(web, into: id, apps: apps)
        XCTAssertEqual(d.groups.map(\.name), ["Work"])
        XCTAssertEqual(d.activeID, id)
        XCTAssertEqual(Set(d.active?.windowIDs ?? []), [1, 2, 3, 4])
        XCTAssertEqual(Set(d.active?.apps ?? []), ["dia", "mail", "calc"])
    }

    func testTidyLeavesKeptGroupsAlone() throws {
        var (d, id) = try work()
        d.move(windowID: 6, to: group(d, "Dia")!.id)
        let t = d.tidied(apps: apps, names: names)
        XCTAssertEqual(t.groups.map(\.name), ["Work", "Notes", "Dia"])
        XCTAssertEqual(t.groups.first?.id, id)
        XCTAssertEqual(t.active?.name, "Notes", "the front window's group is on stage")
        XCTAssertEqual(Set(t.groups.flatMap(\.windowIDs)), [1, 2, 3, 4, 6])
    }

    func testUndoKeepsUpWithWindowsOpenedAndClosedSince() {
        let before = desk()
        var d = before.tidied(apps: apps, names: names)
        d.sync(liveWindowIDs: [6, 1, 2, 3], apps: apps, names: names)
        let back = d.undone(to: before)
        XCTAssertEqual(back.groups.map(\.id), before.groups.map(\.id))
        XCTAssertEqual(back.active?.windowIDs, [6, 1, 2])
        XCTAssertEqual(Set(back.groups.flatMap(\.windowIDs)), [1, 2, 3, 6])
    }

    func testScenesRememberTheApps() throws {
        let (d, _) = try work()
        let scene = StageScene(name: "S", desk: d, windows: [:], layouts: [])
        let read = try StageScene.decode(scene.encoded())
        XCTAssertEqual(read.groups.first { $0.name == "Work" }?.apps, ["mail", "calc"])
        XCTAssertNil(read.groups.first { $0.name == "Dia" }?.apps)
    }

    func testAppBroughtForwardJustAfterItsWindowGoesHomeInEitherSetting() throws {
        var (d, id) = try work()
        d.sync(liveWindowIDs: [1, 2, 4], apps: apps, names: names)
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var a = WindowArrivals(startedAt: start, loggedInAt: nil)
        func scan(_ live: [UInt32], front: String, at t: TimeInterval) -> UUID? {
            a.sync(&d, live: live, alive: [], apps: apps.filter { live.contains($0.key) }, names: names, front: front,
                   placement: .currentStage, now: start.addingTimeInterval(t))
        }
        XCTAssertNil(scan([1, 2, 4], front: "dia", at: 10))
        XCTAssertNil(scan([7, 1, 2, 4], front: "dia", at: 20))
        XCTAssertEqual(scan([7, 1, 2, 4], front: "mail", at: 20.5), id)
    }
}
