import XCTest
@testable import StageOneCore

final class PasteShelfTests: XCTestCase {
    private let a = UUID(), b = UUID()
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func clip(_ text: String, on stage: UUID, at seconds: TimeInterval = 0) -> Clip {
        Clip(stage: stage, app: "Notes", window: "Plan", date: t0.addingTimeInterval(seconds), items: [[Clip.textType: Data(text.utf8)]])
    }

    func testEachStageKeepsItsOwnClipsNewestFirst() {
        var s = PasteShelf()
        s.add(clip("one", on: a)); s.add(clip("two", on: b, at: 1)); s.add(clip("three", on: a, at: 2))
        XCTAssertEqual(s.clips(on: a, now: t0).map(\.text), ["three", "one"])
        XCTAssertEqual(s.clips(on: b, now: t0).map(\.text), ["two"])
        s.clear(stage: a)
        XCTAssertEqual(s.clips.map(\.text), ["two"])
    }

    func testCopyingAgainMovesToTheTop() {
        var s = PasteShelf()
        s.add(clip("one", on: a)); s.add(clip("two", on: a, at: 1)); s.add(clip("one", on: a, at: 2))
        XCTAssertEqual(s.clips.map(\.text), ["one", "two"])
    }

    func testKeeps20PerStageFor24Hours() {
        var s = PasteShelf()
        s.add(clip("other", on: b))
        for i in 0..<25 { s.add(clip("\(i)", on: a, at: Double(i))) }
        XCTAssertEqual(s.clips(on: a, now: t0).map(\.text), (5..<25).reversed().map(String.init))
        XCTAssertEqual(s.clips(on: b, now: t0).count, 1)
        let nextDay = t0.addingTimeInterval(24 * 60 * 60 + 10)
        XCTAssertEqual(s.clips(on: a, now: nextDay).last?.text, "10")
        s.prune(now: nextDay)
        XCTAssertEqual(s.clips.count, 15)
    }

    func testHugeAndEmptyClipsStayOffAndMemoryIsLimited() {
        var s = PasteShelf()
        s.add(clip("  \n", on: a))
        s.add(Clip(stage: a, app: "Preview", date: t0, items: [[Clip.pngType: Data(count: ClipPolicy.maxBytes + 1)]]))
        XCTAssertTrue(s.clips.isEmpty)
        for i in 0..<12 {
            let picture = Data(repeating: UInt8(i), count: ClipPolicy.maxBytes)
            s.add(Clip(stage: i < 6 ? a : b, app: "Preview", date: t0.addingTimeInterval(Double(i)), items: [[Clip.pngType: picture]]))
        }
        XCTAssertEqual(s.clips.count, 10)
        XCTAssertEqual(s.clips.last?.date, t0.addingTimeInterval(2))
    }

    func testPasswordsAndPrivateSourcesAreSkipped() {
        let list = PrivateList(apps: ["com.apple.mail"], titles: [.init(pattern: "Bank")])
        let notes = ClipPolicy.Source(bundleID: "com.apple.Notes", titles: ["Plan"])
        let text = [Clip.textType]
        XCTAssertTrue(ClipPolicy.allows(types: text, sources: [notes], privateList: list))
        XCTAssertFalse(ClipPolicy.allows(types: text + ["org.nspasteboard.ConcealedType"], sources: [notes], privateList: list))
        XCTAssertFalse(ClipPolicy.allows(types: text, sources: [], privateList: list))
        // Copied in Mail, then switched to Notes before the change was noticed.
        let mail = ClipPolicy.Source(bundleID: "com.apple.mail", titles: [])
        XCTAssertFalse(ClipPolicy.allows(types: text, sources: [mail, notes], privateList: list))
        let browser = ClipPolicy.Source(bundleID: "com.apple.Safari", titles: ["News", "My Bank"])
        XCTAssertFalse(ClipPolicy.allows(types: text, sources: [browser], privateList: list))
    }

    func testKindsAndPreviews() {
        let file = Clip(stage: a, app: "Finder", date: t0, items: [
            [Clip.fileType: Data("file:///tmp/My%20plan.pdf".utf8), Clip.textType: Data("My plan.pdf".utf8)]])
        XCTAssertEqual(file.kind, .files)
        XCTAssertEqual(file.preview, "My plan.pdf")
        XCTAssertEqual(clip("  a\n\n  b ", on: a).preview, "a b")
        XCTAssertEqual(Clip(stage: a, app: "Preview", date: t0, items: [[Clip.pngType: Data([1])]]).kind, .picture)
    }

    func testFilterMatchesTextAppAndWindow() {
        let clips = [clip("Café at noon", on: a), clip("other", on: a)]
        XCTAssertEqual(PasteShelf.filter(clips, query: "cafe").map(\.text), ["Café at noon"])
        XCTAssertEqual(PasteShelf.filter(clips, query: "plan").count, 2)
        XCTAssertEqual(PasteShelf.filter(clips, query: " ").count, 2)
    }
}
