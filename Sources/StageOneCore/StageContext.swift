import Foundation

// SO-140: what is *in* a stage. A pure text collector over any accessibility-like tree,
// and the context card that Stageshot (SO-141) and the agent bridge (SO-142) hand out.

/// One node of an accessibility-like tree. WindowKit adapts AXUIElement to it;
/// tests use a plain struct.
public protocol TextNode {
    var role: String? { get }
    var subrole: String? { get }
    /// The node's value as text (AXValue), when it has one.
    var value: String? { get }
    /// The node's title or description, for headings and buttons.
    var title: String? { get }
    var isHidden: Bool { get }
    func children() -> [Self]
}

/// Walks a tree and keeps its readable text, within limits.
public enum TextCollector {
    public struct Limits: Sendable, Equatable {
        public var maxNodes: Int
        public var maxDepth: Int
        public var maxCharacters: Int
        public init(maxNodes: Int = 4_000, maxDepth: Int = 60, maxCharacters: Int = 20_000) {
            self.maxNodes = maxNodes; self.maxDepth = maxDepth; self.maxCharacters = maxCharacters
        }
        public static let standard = Limits()
    }

    public struct Result: Sendable, Equatable {
        public var text: String
        /// True when a limit or the deadline cut the walk short.
        public var truncated: Bool
        public var nodesVisited: Int
    }

    /// Roles whose value is the text a person reads.
    static let valueRoles: Set<String> = ["AXStaticText", "AXTextArea", "AXTextField", "AXComboBox"]
    /// Roles whose whole subtree is their value (don't read their children too).
    static let leafRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox"]
    static let secure = "AXSecureTextField"

    /// - Parameter expired: checked as the walk goes; return true to stop (the time budget).
    public static func collect<N: TextNode>(_ root: N, limits: Limits = .standard,
                                            expired: () -> Bool = { false }) -> Result {
        var lines: [String] = []
        var count = 0
        var visited = 0
        var truncated = false

        func add(_ raw: String) -> Bool {
            for piece in raw.split(whereSeparator: \.isNewline) {
                let line = piece.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
                guard !line.isEmpty, line != lines.last else { continue }
                let cost = line.count + (lines.isEmpty ? 0 : 1)
                if count + cost > limits.maxCharacters {
                    let room = limits.maxCharacters - count - (lines.isEmpty ? 0 : 1)
                    if room > 0 { lines.append(String(line.prefix(room))); count = limits.maxCharacters }
                    truncated = true
                    return false
                }
                lines.append(line)
                count += cost
            }
            return true
        }

        func walk(_ node: N, depth: Int) -> Bool {
            if visited >= limits.maxNodes || depth > limits.maxDepth || expired() { truncated = true; return false }
            visited += 1
            if node.isHidden || node.role == secure || node.subrole == secure { return true }
            let role = node.role ?? ""
            if valueRoles.contains(role), let v = node.value, !add(v) { return false }
            if leafRoles.contains(role) { return true }
            let kids = node.children()
            if kids.isEmpty, !valueRoles.contains(role), role == "AXHeading" || role == "AXButton" || role == "AXLink",
               let t = node.title ?? node.value, !add(t) { return false }
            for k in kids where !walk(k, depth: depth + 1) { return false }
            return true
        }

        _ = walk(root, depth: 0)
        return Result(text: lines.joined(separator: "\n"), truncated: truncated, nodesVisited: visited)
    }
}

/// One window in a context card.
public struct WindowContext: Codable, Sendable, Equatable {
    public var app: String
    public var bundleID: String
    public var title: String
    /// File path of the document, from AXDocument.
    public var path: String?
    /// Web page address, from the window's web area.
    public var url: String?
    public var selection: String?
    /// Nil when the text couldn't be read (no Accessibility, or the app exposes none).
    public var text: String?
    public var truncated: Bool
    /// A picture of the window on disk (SO-141).
    public var imagePath: String?

    public init(app: String, bundleID: String, title: String, path: String? = nil, url: String? = nil,
                selection: String? = nil, text: String? = nil, truncated: Bool = false, imagePath: String? = nil) {
        self.app = app; self.bundleID = bundleID; self.title = title; self.path = path; self.url = url
        self.selection = selection; self.text = text; self.truncated = truncated; self.imagePath = imagePath
    }
}

/// A stage's content: what Stageshot copies and `get_stage_context` returns.
public struct StageContext: Codable, Sendable, Equatable {
    public var group: String
    public var capturedAt: Date
    public var windows: [WindowContext]
    /// Windows on the private list that were left out.
    public var privateLeftOut: Int

    public init(group: String, capturedAt: Date, windows: [WindowContext], privateLeftOut: Int = 0) {
        self.group = group; self.capturedAt = capturedAt; self.windows = windows; self.privateLeftOut = privateLeftOut
    }

    /// Splits windows into those to capture and the count left out by the private list.
    public static func filter<W>(_ windows: [W], privateList: PrivateList,
                                 bundleID: (W) -> String, title: (W) -> String) -> (kept: [W], leftOut: Int) {
        let kept = windows.filter { !privateList.isPrivate(bundleID: bundleID($0), title: title($0)) }
        return (kept, windows.count - kept.count)
    }

    /// The card as Markdown, for the clipboard and for agents.
    public func markdown() -> String {
        var out = ["## Stage: \(group)"]
        if windows.isEmpty { out.append("No windows on this stage.") }
        for w in windows {
            out.append("")
            out.append("### \(w.app) · \(w.title.isEmpty ? "Untitled" : w.title)")
            if let p = w.path { out.append(p) }
            if let u = w.url { out.append(u) }
            if let s = w.selection?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                out.append(contentsOf: s.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 })
            }
            if let t = w.text, !t.isEmpty {
                let fence = Self.fence(for: t)
                out.append(fence)
                out.append(t)
                out.append(fence)
                if w.truncated { out.append("(text cut short)") }
            } else {
                out.append("No text available (picture only).")
            }
        }
        if privateLeftOut > 0 {
            out.append("")
            out.append(privateLeftOut == 1 ? "1 private window left out." : "\(privateLeftOut) private windows left out.")
        }
        return out.joined(separator: "\n")
    }

    /// A code fence longer than any run of backticks in the text.
    static func fence(for text: String) -> String {
        var longest = 0, run = 0
        for c in text { if c == "`" { run += 1; longest = max(longest, run) } else { run = 0 } }
        return String(repeating: "`", count: max(3, longest + 1))
    }
}
