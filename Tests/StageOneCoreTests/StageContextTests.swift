import XCTest
@testable import StageOneCore

/// A plain tree standing in for AXUIElement.
private struct Node: TextNode {
    var role: String?
    var subrole: String? = nil
    var value: String? = nil
    var title: String? = nil
    var isHidden = false
    var kids: [Node] = []
    func children() -> [Node] { kids }

    static func text(_ s: String) -> Node { Node(role: "AXStaticText", value: s) }
    static func group(_ kids: [Node]) -> Node { Node(role: "AXGroup", kids: kids) }
}

final class StageContextTests: XCTestCase {
    func testReadingOrder() {
        let tree = Node.group([.text("Title"), .group([.text("First"), .text("Second")]), .text("Last")])
        let r = TextCollector.collect(tree)
        XCTAssertEqual(r.text, "Title\nFirst\nSecond\nLast")
        XCTAssertFalse(r.truncated)
    }

    func testSecureFieldsAndHiddenNodesAreSkipped() {
        let form = Node.group([
            .text("Sign in"),
            Node(role: "AXTextField", value: "lee@example.com"),
            Node(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2"),
            Node(role: "AXSecureTextField", value: "hunter3"),
            Node(role: "AXGroup", isHidden: true, kids: [.text("hidden")]),
        ])
        let r = TextCollector.collect(form)
        XCTAssertEqual(r.text, "Sign in\nlee@example.com")
        XCTAssertFalse(r.text.contains("hunter"))
    }

    func testCharacterCap() {
        let long = String(repeating: "a", count: 30_000)
        let r = TextCollector.collect(Node(role: "AXTextArea", value: long))
        XCTAssertEqual(r.text.count, 20_000)
        XCTAssertTrue(r.truncated)
    }

    func testRepeatedLinesAndWhitespaceCollapse() {
        let tree = Node.group([.text("Save"), .text("Save"), .text("  spaced \t out  "), .text("   "), .text("Save")])
        XCTAssertEqual(TextCollector.collect(tree).text, "Save\nspaced out\nSave")
    }

    func testNodeCapStops() {
        let tree = Node.group((0..<50).map { .text("line \($0)") })
        let r = TextCollector.collect(tree, limits: .init(maxNodes: 11))
        XCTAssertTrue(r.truncated)
        XCTAssertEqual(r.nodesVisited, 11)
        XCTAssertEqual(r.text.split(separator: "\n").count, 10)
    }

    func testDeadlineStops() {
        var calls = 0
        let tree = Node.group((0..<20).map { .text("line \($0)") })
        let r = TextCollector.collect(tree) { calls += 1; return calls > 3 }
        XCTAssertTrue(r.truncated)
        XCTAssertEqual(r.text, "line 0\nline 1")
    }

    func testTextAreaChildrenAreNotReadTwice() {
        let area = Node(role: "AXTextArea", value: "body", kids: [.text("body")])
        XCTAssertEqual(TextCollector.collect(Node.group([area])).text, "body")
    }

    func testHeadingsAndLinksWithoutChildrenUseTitle() {
        let tree = Node.group([Node(role: "AXHeading", title: "Pricing"), Node(role: "AXLink", title: "Docs", kids: [.text("Docs")])])
        XCTAssertEqual(TextCollector.collect(tree).text, "Pricing\nDocs")
    }

    func testPrivateFilter() {
        let windows = [("com.apple.Safari", "Docs"), ("com.apple.mail", "Inbox"), ("com.apple.Notes", "Ideas")]
        let (kept, left) = StageContext.filter(windows, privateList: PrivateList(), bundleID: { $0.0 }, title: { $0.1 })
        XCTAssertEqual(kept.map(\.1), ["Docs", "Ideas"])
        XCTAssertEqual(left, 1)
    }

    func testMarkdown() {
        let card = StageContext(group: "Client work", capturedAt: Date(timeIntervalSince1970: 0), windows: [
            WindowContext(app: "Keynote", bundleID: "com.apple.iWork.Keynote", title: "Alpaco pitch",
                          path: "/Users/lee/pitch.key", selection: "Why now", text: "Slide 4", truncated: true),
            WindowContext(app: "Safari", bundleID: "com.apple.Safari", title: "", url: "https://example.com"),
        ], privateLeftOut: 1)
        XCTAssertEqual(card.markdown(), """
        ## Stage: Client work

        ### Keynote · Alpaco pitch
        /Users/lee/pitch.key
        > Why now
        ```
        Slide 4
        ```
        (text cut short)

        ### Safari · Untitled
        https://example.com
        No text available (picture only).

        1 private window left out.
        """)
    }

    func testFenceOutgrowsBackticksInText() {
        XCTAssertEqual(StageContext.fence(for: "plain"), "```")
        XCTAssertEqual(StageContext.fence(for: "has ```swift fences"), "````")
    }

    func testContextRoundTripsAsJSON() throws {
        let card = StageContext(group: "G", capturedAt: Date(timeIntervalSince1970: 100),
                                windows: [WindowContext(app: "A", bundleID: "a", title: "t", text: "x", imagePath: "/tmp/1.jpg")])
        let data = try JSONEncoder().encode(card)
        XCTAssertEqual(try JSONDecoder().decode(StageContext.self, from: data), card)
    }

    func testFinderSnippet() {
        XCTAssertEqual(TextFinder.snippet(of: "invoice", in: "Your INVOICE is due", radius: 4), "…our INVOICE is …")
        XCTAssertEqual(TextFinder.snippet(of: "cafe", in: "Café hours"), "Café hours")
        XCTAssertNil(TextFinder.snippet(of: "x", in: "abc"))
        XCTAssertNil(TextFinder.snippet(of: "  ", in: "abc"))
        XCTAssertEqual(TextFinder.snippet(of: "b", in: "a\nb\nc"), "a b c")
    }

    func testFinderChecksTitleBeforeText() {
        let w = WindowContext(app: "Mail", bundleID: "m", title: "Invoice 2041", text: "pay invoice 2041 soon")
        XCTAssertEqual(TextFinder.hit("invoice 2041", in: w, group: "Admin")?.snippet, "Invoice 2041")
        XCTAssertNil(TextFinder.hit("payroll", in: w, group: "Admin"))
    }
}
