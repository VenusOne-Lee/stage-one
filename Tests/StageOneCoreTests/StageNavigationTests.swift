import XCTest
@testable import StageOneCore

/// SO-155: full keyboard control.
final class StageNavigationTests: XCTestCase {
    private func desk(_ n: Int, active: Int = 0) -> Desk {
        let groups = (0..<n).map { StageGroup(name: "G\($0)") }
        return Desk(groups: groups, activeID: n > 0 ? groups[active].id : nil)
    }

    func testNeighbourWraps() {
        let d = desk(3, active: 2)
        XCTAssertEqual(d.neighbour(1), d.groups[0].id)
        XCTAssertEqual(d.neighbour(-1), d.groups[1].id)
        let first = desk(3)
        XCTAssertEqual(first.neighbour(-1), first.groups[2].id)
        XCTAssertNil(desk(1).neighbour(1))
        XCTAssertNil(desk(0).neighbour(1))
    }

    func testLastTogglesBetweenTwo() {
        var d = desk(3), h = StageHistory()
        let (a, b) = (d.groups[0].id, d.groups[2].id)
        h.visit(a)
        XCTAssertNil(h.last(in: d))
        d.activeID = b
        h.visit(b)
        XCTAssertEqual(h.last(in: d), a)
        d.activeID = a
        h.visit(a)
        h.visit(a)
        XCTAssertEqual(h.last(in: d), b)
    }

    func testLastSkipsRemovedGroups() {
        var d = desk(3), h = StageHistory()
        for g in d.groups { h.visit(g.id) }
        d.activeID = d.groups[2].id
        let oldest = d.groups[0].id
        d.remove(d.groups[1].id)
        XCTAssertEqual(h.last(in: d), oldest)
        d.remove(oldest)
        XCTAssertNil(h.last(in: d))
    }

    func testHistoryIsBounded() {
        var h = StageHistory()
        let d = desk(2)
        h.visit(d.groups[1].id)
        for _ in 0..<100 { h.visit(UUID()) }
        XCTAssertNil(h.last(in: d))
    }

    func testWindowCycleReachesEveryWindow() {
        // Stacking order changes as each window is raised.
        var stack: [UInt32] = [30, 10, 20]
        var seen: [UInt32] = []
        for _ in 0..<3 {
            guard let next = WindowCycle.next(in: stack, after: stack.first) else { return XCTFail("no window") }
            seen.append(next)
            stack.removeAll { $0 == next }
            stack.insert(next, at: 0)
        }
        XCTAssertEqual(seen, [10, 20, 30])
        XCTAssertEqual(WindowCycle.next(in: [30, 10], after: 99), 30)
        XCTAssertEqual(WindowCycle.next(in: [30, 10], after: nil), 30)
        XCTAssertNil(WindowCycle.next(in: [30], after: 30))
        XCTAssertNil(WindowCycle.next(in: [], after: nil))
    }

    // MARK: Shortcut plan

    func testDefaultsDoNotCollide() {
        let plan = ShortcutPlan(overrides: [:], groupKeys: .option, moveKeys: .controlOption)
        XCTAssertTrue(plan.blocked.isEmpty)
        XCTAssertEqual(plan.active.count, LayoutShortcut.allCases.count + 1 + 18)
        XCTAssertEqual(LayoutShortcut.nextGroup.defaultShortcut.display, "⌃⌥⇥")
        XCTAssertEqual(LayoutShortcut.previousGroup.defaultShortcut.display, "⌃⌥⇧⇥")
        XCTAssertEqual(LayoutShortcut.lastGroup.defaultShortcut.display, "⌃⌥L")
        XCTAssertEqual(LayoutShortcut.cycleWindows.defaultShortcut.display, "⌃⌥W")
        XCTAssertEqual(LayoutShortcut.moveToNewGroup.defaultShortcut.display, "⌃⌥0")
    }

    func testDigitsAndOff() {
        XCTAssertEqual(DigitModifier.option.shortcuts.map(\.display), (1...9).map { "⌥\($0)" })
        let off = ShortcutPlan(overrides: [:], groupKeys: nil, moveKeys: nil)
        XCTAssertEqual(off.active.count, LayoutShortcut.allCases.count + 1)
    }

    func testPickedShortcutBeatsANewDefault() {
        let mine = LayoutShortcut.lastGroup.defaultShortcut
        let plan = ShortcutPlan(overrides: [LayoutShortcut.fill.rawValue: mine,
                                            LayoutShortcut.grid.rawValue: DigitModifier.controlOption.shortcuts[2]],
                                groupKeys: .option, moveKeys: .controlOption)
        XCTAssertEqual(plan.blocked, [.action(.lastGroup): .action(.fill), .moveToGroup(3): .action(.grid)])
        XCTAssertEqual(Set(plan.active.map(\.shortcut)).count, plan.active.count)
    }

    func testNeededCharacters() {
        let german = ["¡", "“", "¶", "¢", "[", "]", "|", "{", "}"]
        XCTAssertEqual(DigitModifier.neededCharacters(typed: german).map { $0.digit }, [5, 6, 7, 8, 9])
        let us = ["¡", "™", "£", "¢", "∞", "§", "¶", "•", "ª"]
        XCTAssertTrue(DigitModifier.neededCharacters(typed: us).isEmpty)
        XCTAssertEqual(DigitModifier.neededCharacters(typed: ["", "€", "#"]).map { $0.character }, ["€", "#"])
    }
}
