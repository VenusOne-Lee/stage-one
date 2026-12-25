import XCTest
@testable import StageOneCore

/// SO-080: the command bar's filtering and selection.
final class PaletteTests: XCTestCase {
    // SO-143: text inside windows

    private func read(_ id: UInt32, _ group: String, _ title: String, _ text: String?) -> ReadWindow {
        ReadWindow(id: id, group: group, context: WindowContext(app: "Notes", bundleID: "com.apple.Notes", title: title, text: text))
    }

    func testTextInsideAWindowIsFoundBelowTitles() {
        let windows = [read(7, "Admin", "Untitled", "Totals\nInvoice 2041 is due on Friday"), read(8, "Build", "Untitled", "nothing here")]
        let titled = PaletteItem(.window, "Invoice list", hint: "Admin", action: .focusWindow(9))
        let rows = Palette.search([titled], windows: windows, query: "invoice")
        XCTAssertEqual(rows.map(\.kind), [.window, .text])
        XCTAssertEqual(rows.last?.action, .focusWindow(7))
        XCTAssertEqual(rows.last?.title, "Totals Invoice 2041 is due on Friday")
        XCTAssertEqual(rows.last?.hint, "Notes · Admin")
    }

    func testTextRowsSkipTitleMatchesShortQueriesAndUnreadWindows() {
        let titled = read(1, "Admin", "Invoice 2041", "Invoice 2041")
        XCTAssertTrue(Palette.textRows([titled], query: "invoice").isEmpty)
        XCTAssertTrue(Palette.textRows([read(2, "A", "", "i")], query: "i").isEmpty)
        XCTAssertTrue(Palette.textRows([read(3, "A", "", nil)], query: "invoice").isEmpty)
    }

    func testTextRowsAreLimitedAndLateOnesGoLast() {
        let windows = (0..<10).map { read(UInt32($0), "A", "", "invoice \($0)") }
        let early = Palette.search([], windows: Array(windows.prefix(2)), query: "invoice")
        let all = Palette.search([], windows: windows, query: "invoice")
        XCTAssertEqual(all.count, Palette.textLimit)
        XCTAssertEqual(Array(all.prefix(2)), early)
    }

    func testSearching40FullWindowsTakesUnder300ms() {
        let line = "Réunion notes about the quarterly budget and who owns what\n"
        let text = String(repeating: line, count: 20_000 / line.count)
        let windows = (0..<40).map { read(UInt32($0), "A", "Window \($0)", text) }
        var best = Double.infinity
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            XCTAssertTrue(Palette.search([], windows: windows, query: "not in there").isEmpty)
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        print("Searched 40 windows of 20,000 characters in \(best) ms")
        XCTAssertLessThan(best, 300)
    }

    let g = UUID()
    var items: [PaletteItem] {
        [
            PaletteItem(.group, "Build", hint: "⌥1", action: .switchGroup(g)),
            PaletteItem(.scene, "Restore Deep work", action: .restoreScene("Deep work")),
            PaletteItem(.scene, "Save this desk as a scene", hint: "⌘⇧S", action: .saveScene),
            PaletteItem(.arrange, "Arrange: Grid", action: .arrange(.grid)),
            PaletteItem(.window, "Inbox – Mail", hint: "Build", action: .focusWindow(42)),
        ]
    }

    func testEmptyQueryKeepsOrderAndLimit() {
        XCTAssertEqual(Palette.filter(items, query: "").map(\.title), items.map(\.title))
        XCTAssertEqual(Palette.filter(items, query: " ", limit: 2).count, 2)
    }

    func testTitleMatchesRankFirst() {
        XCTAssertEqual(Palette.filter(items, query: "deep").first?.action, .restoreScene("Deep work"))
        XCTAssertEqual(Palette.filter(items, query: "grid").first?.action, .arrange(.grid))
    }

    func testTypeAndHintAlsoMatch() {
        XCTAssertEqual(Palette.filter(items, query: "window").map(\.action), [.focusWindow(42)])
        // A window is found by the group it's in, below the group itself.
        let build = Palette.filter(items, query: "build").map(\.action)
        XCTAssertEqual(build.first, .switchGroup(g))
        XCTAssertTrue(build.contains(.focusWindow(42)))
    }

    func testNoMatch() {
        XCTAssertTrue(Palette.filter(items, query: "zzz").isEmpty)
    }

    func testSelectionStaysInRange() {
        XCTAssertEqual(Palette.move(0, by: -1, count: 5), 0)
        XCTAssertEqual(Palette.move(3, by: 1, count: 5), 4)
        XCTAssertEqual(Palette.move(4, by: 1, count: 5), 4)
        XCTAssertEqual(Palette.move(2, by: 1, count: 0), 0)
    }

    func testRewindTitle() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_762_400_000) // a Thursday
        XCTAssertTrue(Palette.rewindTitle(now.addingTimeInterval(-600), now: now, calendar: cal).hasPrefix("Rewind to "))
        XCTAssertFalse(Palette.rewindTitle(now.addingTimeInterval(-600), now: now, calendar: cal).contains(" ", after: 10))
        XCTAssertEqual(Palette.rewindTitle(now.addingTimeInterval(-3 * 86400), now: now, calendar: cal).split(separator: " ").count, 4)
    }
}

private extension String {
    func contains(_ s: String, after i: Int) -> Bool { dropFirst(i).contains(s) }
}
