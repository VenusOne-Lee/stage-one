import XCTest
@testable import StageOneCore

/// SO-153: ids for identical monitors.
final class DisplayIdentityTests: XCTestCase {
    private func monitor(_ uuid: String?, x: CGFloat, base: String = "10AC-A0C4-0") -> DisplayIdentity.Connected {
        .init(base: base, uuid: uuid, origin: CGPoint(x: x, y: 0))
    }

    func testSingleDisplayKeepsTheSavedID() {
        var slots: [String: [String]] = [:]
        XCTAssertEqual(DisplayIdentity.assign([monitor("A", x: 0)], slots: &slots), ["10AC-A0C4-0"])
        // A new port gives a new UUID; the id stays.
        XCTAssertEqual(DisplayIdentity.assign([monitor("Z", x: 0)], slots: &slots), ["10AC-A0C4-0"])
        XCTAssertEqual(slots["10AC-A0C4-0"], ["Z"])
    }

    func testTwinsGetDifferentIDsThatStick() {
        var slots: [String: [String]] = [:]
        XCTAssertEqual(DisplayIdentity.assign([monitor("B", x: 1920), monitor("A", x: 0)], slots: &slots),
                       ["10AC-A0C4-0#2", "10AC-A0C4-0"])
        // Swapping sides, or unplugging the first, doesn't rename them.
        XCTAssertEqual(DisplayIdentity.assign([monitor("B", x: 0), monitor("A", x: 1920)], slots: &slots),
                       ["10AC-A0C4-0#2", "10AC-A0C4-0"])
        XCTAssertEqual(DisplayIdentity.assign([monitor("B", x: 0)], slots: &slots), ["10AC-A0C4-0#2"])
        // One twin on a new port takes the free slot, not a third one.
        XCTAssertEqual(DisplayIdentity.assign([monitor("C", x: 0), monitor("B", x: 1920)], slots: &slots),
                       ["10AC-A0C4-0", "10AC-A0C4-0#2"])
    }

    func testMissingOrRepeatedUUIDsStillGiveUniqueIDs() {
        var slots: [String: [String]] = [:]
        let ids = DisplayIdentity.assign([monitor(nil, x: 0), monitor(nil, x: 10), monitor("A", x: 20), monitor("A", x: 30)], slots: &slots)
        XCTAssertEqual(Set(ids).count, 4)
        XCTAssertEqual(ids.first, "10AC-A0C4-0")
    }

    func testDifferentModelsAreIndependent() {
        var slots: [String: [String]] = [:]
        XCTAssertEqual(DisplayIdentity.assign([monitor("A", x: 0, base: "one"), monitor("B", x: 1, base: "two")], slots: &slots), ["one", "two"])
    }
}

/// SO-153: what each display setup remembers and what goes back.
final class DisplayMemoryTests: XCTestCase {
    private let laptop = DisplaySetup.Display(id: "laptop", frame: CGRect(x: 0, y: 0, width: 1500, height: 1000),
                                              usable: CGRect(x: 200, y: 30, width: 1300, height: 900))
    private let external = DisplaySetup.Display(id: "external", frame: CGRect(x: 1500, y: 0, width: 2500, height: 1400),
                                                usable: CGRect(x: 1700, y: 30, width: 2300, height: 1370))
    private var docked: DisplaySetup { DisplaySetup(displays: [laptop, external]) }
    private var undocked: DisplaySetup { DisplaySetup(displays: [laptop]) }

    private let onLaptop = CGRect(x: 300, y: 100, width: 600, height: 500)
    private let onExternal = CGRect(x: 2000, y: 200, width: 1000, height: 800)

    private func window(_ id: UInt32, _ frame: CGRect, pid: Int32 = 1, title: String = "w", app: String = "app") -> WindowSnapshot {
        WindowSnapshot(windowID: id, pid: pid, bundleID: app, appName: app, title: title, frame: frame, displayID: "")
    }

    private func live(_ id: UInt32, _ frame: CGRect, parked: Bool = false, pid: Int32 = 1, title: String = "w") -> DisplayRestore.Live {
        .init(snapshot: window(id, frame, pid: pid, title: title), parked: parked)
    }

    /// Docked with window 1 on the external display, then unplugged and settled at `folded`.
    private func afterUnplug(folded: CGRect) -> (DisplayMemory, DisplayArrangement) {
        var m = DisplayMemory()
        m.record(DisplayArrangement(setup: docked, windows: [window(1, onExternal)]))
        let now = DisplayArrangement(setup: undocked, windows: [window(1, folded)])
        m.record(now)
        m.placed = now
        return (m, now)
    }

    func testUnplugFoldsFromTheLastGoodFrameNotTheScrambledOne() {
        let last = DisplayArrangement(setup: docked, windows: [window(1, onExternal), window(2, onLaptop), window(3, onExternal)])
        let plan = DisplayRestore.plan(last: last, memory: DisplayMemory(), now: undocked, live: [
            live(1, CGRect(x: 0, y: 0, width: 500, height: 500)),
            live(2, CGRect(x: 40, y: 40, width: 600, height: 500)),
            live(3, onExternal, parked: true),
        ])
        let folded = DisplayFold.fold(onExternal, from: external.usable, to: laptop.usable)
        XCTAssertEqual(plan.frames, [1: folded, 2: onLaptop, 3: folded])
        XCTAssertEqual(plan.folded, [1, 3])
        XCTAssertTrue(plan.restored.isEmpty)
        XCTAssertTrue(laptop.usable.contains(folded))
    }

    func testReplugPutsUntouchedWindowsBack() {
        let folded = CGRect(x: 300, y: 60, width: 1000, height: 800)
        let (m, last) = afterUnplug(folded: folded)
        let plan = DisplayRestore.plan(last: last, memory: m, now: docked, live: [live(1, folded)])
        XCTAssertEqual(plan.frames[1], onExternal)
        XCTAssertEqual(plan.restored, [1])
    }

    func testReplugLeavesWindowsTheUserMoved() {
        let (m, _) = afterUnplug(folded: CGRect(x: 300, y: 60, width: 1000, height: 800))
        let last = DisplayArrangement(setup: undocked, windows: [window(1, onLaptop)])
        let plan = DisplayRestore.plan(last: last, memory: m, now: docked, live: [live(1, onLaptop)])
        XCTAssertEqual(plan.frames[1], onLaptop)
        XCTAssertTrue(plan.restored.isEmpty)
        // A layout moves windows by itself, so those still go back.
        let laidOut = DisplayRestore.plan(last: last, memory: m, now: docked, live: [live(1, onLaptop)], laidOut: [1])
        XCTAssertEqual(laidOut.frames[1], onExternal)
    }

    func testSmallDriftIsNotAMove() {
        let folded = CGRect(x: 300, y: 60, width: 1000, height: 800)
        let (m, _) = afterUnplug(folded: folded)
        let last = DisplayArrangement(setup: undocked, windows: [window(1, CGRect(x: 300, y: 60, width: 994, height: 793))])
        XCTAssertEqual(DisplayRestore.plan(last: last, memory: m, now: docked, live: [live(1, folded)]).restored, [1])
    }

    func testRecordOfAnotherSetupDoesNotCountAsMoved() {
        var (m, last) = afterUnplug(folded: onLaptop)
        m.placed = DisplayArrangement(setup: docked, windows: [window(1, onExternal)])
        last.windows = [window(1, onLaptop)]
        XCTAssertEqual(DisplayRestore.plan(last: last, memory: m, now: docked, live: [live(1, onLaptop)]).restored, [1])
    }

    func testWakingWithTheSameDisplaysUndoesTheShuffle() {
        let last = DisplayArrangement(setup: docked, windows: [window(1, onExternal), window(2, onLaptop)])
        let plan = DisplayRestore.plan(last: last, memory: DisplayMemory(), now: docked, live: [
            live(1, CGRect(x: 10, y: 40, width: 1000, height: 800)), live(2, onLaptop), live(9, onLaptop),
        ])
        XCTAssertEqual(plan.frames, [1: onExternal, 2: onLaptop])
        XCTAssertTrue(plan.restored.isEmpty)
        XCTAssertTrue(plan.folded.isEmpty)
    }

    func testNewWindowIsOnlyMovedWhenItIsOffEveryDisplay() {
        let last = DisplayArrangement(setup: docked)
        let plan = DisplayRestore.plan(last: last, memory: DisplayMemory(), now: undocked,
                                       live: [live(1, onLaptop), live(2, onExternal)])
        XCTAssertNil(plan.frames[1])
        XCTAssertTrue(plan.frames[2].map(laptop.usable.contains) ?? false)
    }

    func testRestoreAdaptsToAChangedDock() {
        let (m, last) = afterUnplug(folded: onLaptop)
        var moved = external
        moved.usable = CGRect(x: 1700, y: 30, width: 2300, height: 1270)
        let plan = DisplayRestore.plan(last: last, memory: m, now: DisplaySetup(displays: [laptop, moved]), live: [live(1, onLaptop)])
        XCTAssertEqual(plan.frames[1], Reflow.remap(onExternal, from: external.usable, to: moved.usable))
    }

    func testReplugOnTheOtherSideUsesTheSameDisplaysArrangement() {
        let (m, last) = afterUnplug(folded: onLaptop)
        let left = DisplaySetup.Display(id: "external", frame: CGRect(x: -2500, y: 0, width: 2500, height: 1400),
                                        usable: CGRect(x: -2300, y: 30, width: 2300, height: 1370))
        let plan = DisplayRestore.plan(last: last, memory: m, now: DisplaySetup(displays: [laptop, left]), live: [live(1, onLaptop)])
        XCTAssertEqual(plan.frames[1], onExternal.offsetBy(dx: -4000, dy: 0))
    }

    func testMovedMenuBarShiftsWindowsOnce() {
        // The external becomes the main display: every coordinate shifts by its old origin.
        let main = DisplaySetup.Display(id: "external", frame: external.frame.offsetBy(dx: -1500, dy: 0),
                                        usable: external.usable.offsetBy(dx: -1500, dy: 0))
        let side = DisplaySetup.Display(id: "laptop", frame: laptop.frame.offsetBy(dx: -1500, dy: 0),
                                        usable: laptop.usable.offsetBy(dx: -1500, dy: 0))
        let last = DisplayArrangement(setup: docked, windows: [window(1, onExternal), window(2, onLaptop)])
        var memory = DisplayMemory()
        memory.record(last)
        let plan = DisplayRestore.plan(last: last, memory: memory, now: DisplaySetup(displays: [main, side]), live: [
            live(1, onExternal.offsetBy(dx: -1500, dy: 0)), live(2, onLaptop, parked: true),
        ])
        XCTAssertEqual(plan.frames, [1: onExternal.offsetBy(dx: -1500, dy: 0), 2: onLaptop.offsetBy(dx: -1500, dy: 0)])
        XCTAssertTrue(plan.restored.isEmpty)
    }

    func testRelaunchedAppIsMatchedByIdentity() {
        let (m, _) = afterUnplug(folded: onLaptop)
        let last = DisplayArrangement(setup: undocked, windows: [window(50, onLaptop, pid: 7)])
        let plan = DisplayRestore.plan(last: last, memory: m, now: docked, live: [live(50, onLaptop, pid: 7)])
        XCTAssertEqual(plan.frames[50], onExternal)
    }

    func testReusedWindowIDOfAnotherAppIsNotMatched() {
        let (m, _) = afterUnplug(folded: onLaptop)
        let other = window(1, onLaptop, pid: 7, app: "other")
        let last = DisplayArrangement(setup: undocked, windows: [other])
        let plan = DisplayRestore.plan(last: last, memory: m, now: docked, live: [.init(snapshot: other, parked: false)])
        XCTAssertEqual(plan.frames[1], onLaptop)
    }

    func testUnseenWindowsGoBackLater() {
        let (m, last) = afterUnplug(folded: onLaptop)
        let plan = DisplayRestore.plan(last: last, memory: m, now: docked, live: [], alive: [1])
        XCTAssertEqual(plan.later.map(\.windowID), [1])
        XCTAssertEqual(plan.later.first?.frame, onExternal)
        XCTAssertTrue(DisplayRestore.plan(last: last, memory: m, now: docked, live: [], alive: []).later.isEmpty)
    }

    func testSettling() {
        XCTAssertFalse(DisplayRestore.isSettled(last: docked, now: DisplaySetup(), sinceWake: nil))
        XCTAssertFalse(DisplayRestore.isSettled(last: docked, now: undocked, sinceWake: 1))
        XCTAssertTrue(DisplayRestore.isSettled(last: docked, now: undocked, sinceWake: 6))
        XCTAssertTrue(DisplayRestore.isSettled(last: docked, now: undocked, sinceWake: nil))
        XCTAssertTrue(DisplayRestore.isSettled(last: docked, now: docked, sinceWake: 0))
    }

    func testKeepingUnseenWindows() {
        let older = DisplayArrangement(setup: docked, windows: [window(1, onLaptop), window(2, onExternal), window(3, onExternal)])
        let now = DisplayArrangement(setup: docked, windows: [window(1, onExternal)]).keeping(older, alive: [1, 2])
        XCTAssertEqual(now.windows.map(\.windowID), [1, 2])
        XCTAssertEqual(now.windows.first?.frame, onExternal)
    }

    func testMemoryKeepsTheLatestFewSetups() {
        var m = DisplayMemory()
        for i in 0..<12 {
            let d = DisplaySetup.Display(id: "\(i)", frame: laptop.frame, usable: laptop.usable)
            m.record(DisplayArrangement(setup: DisplaySetup(displays: [d])))
        }
        XCTAssertEqual(m.arrangements.count, DisplayMemory.limit)
        XCTAssertEqual(m.arrangements.first?.setup.ids, ["11"])
        m.record(DisplayArrangement())
        XCTAssertEqual(m.arrangements.first?.setup.ids, ["11"])
        // Recording a known setup replaces it, whatever its usable area.
        var d = m.arrangements[1].setup
        d.displays[0].usable = .zero
        m.record(DisplayArrangement(setup: d))
        XCTAssertEqual(m.arrangements.count, DisplayMemory.limit)
        XCTAssertEqual(m.arrangements.first?.setup, d)
    }

    func testMemoryRoundTrips() throws {
        let (m, _) = afterUnplug(folded: onLaptop)
        XCTAssertEqual(try IPC.decode(DisplayMemory.self, IPC.encode(m)), m)
    }

    func testParkedWindowShowing() {
        XCTAssertFalse(DisplayRestore.isShowing(CGRect(x: 1499, y: 999, width: 800, height: 600), on: [laptop.frame]))
        XCTAssertTrue(DisplayRestore.isShowing(CGRect(x: 1499, y: 999, width: 800, height: 600), on: [laptop.frame, external.frame]))
    }
}
