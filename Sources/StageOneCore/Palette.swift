import Foundation

/// SO-080: one row of the ⌘K command bar.
public struct PaletteItem: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case group = "Group", scene = "Scene", arrange = "Arrange", time = "Time", rules = "Rules", share = "Share", window = "Window"
        /// SO-143: words inside a window.
        case text = "Text"
    }

    public enum Action: Sendable, Equatable {
        case switchGroup(UUID)
        case restoreScene(String)
        case saveScene
        case arrange(LayoutKind)
        case openRewind
        case rewind(Date)
        case openRules
        case focusWindow(UInt32)
        case toggleMeetingMode
        case groupApps
    }

    public var kind: Kind
    public var title: String
    /// Right-hand text: a shortcut (⌥1, ⌘⇧S) or, for windows, the group they're in.
    public var hint: String
    public var action: Action

    public init(_ kind: Kind, _ title: String, hint: String = "", action: Action) {
        self.kind = kind
        self.title = title
        self.hint = hint
        self.action = action
    }
}

/// SO-143: a window's text as the command bar holds it while it is open.
public struct ReadWindow: Sendable, Equatable {
    public var id: UInt32
    public var group: String
    public var context: WindowContext
    public init(id: UInt32, group: String, context: WindowContext) {
        self.id = id; self.group = group; self.context = context
    }
}

/// SO-080: filtering and keyboard selection for the command bar. Pure, so it is tested.
public enum Palette {
    /// Rows shown at once, as in the prototype.
    public static let limit = 12
    /// Rows for text inside windows, below the others.
    public static let textLimit = 6
    /// Shorter queries match nearly every window, so they don't look inside.
    public static let textMinimum = 2

    /// Items for `query`, best first. An empty query keeps the given order.
    /// Titles are matched first; the type and hint ("window", a group name) also match, a
    /// little lower, so "window mail" or "⌥2" find what you'd expect.
    public static func filter(_ items: [PaletteItem], query: String, limit: Int = Palette.limit) -> [PaletteItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Array(items.prefix(limit)) }
        let scored: [(offset: Int, item: PaletteItem, score: Double)] = items.enumerated().compactMap { i, item in
            let onTitle = Fuzzy.score(q, in: item.title)
            let onAll = Fuzzy.score(q, in: "\(item.kind.rawValue) \(item.title) \(item.hint)").map { $0 - 3 }
            guard let s = [onTitle, onAll].compactMap({ $0 }).max() else { return nil }
            return (i, item, s)
        }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }
            .prefix(limit).map(\.item)
    }

    /// SO-143: rows for windows that show `query`, in the given order. A window whose title
    /// has the words is left out, because its own row already matches.
    public static func textRows(_ windows: [ReadWindow], query: String, limit: Int = textLimit) -> [PaletteItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= textMinimum else { return [] }
        var out: [PaletteItem] = []
        for w in windows where out.count < limit {
            guard TextFinder.snippet(of: q, in: w.context.title) == nil,
                  let hit = TextFinder.hit(q, in: w.context, group: w.group, radius: 24) else { continue }
            out.append(PaletteItem(.text, hit.snippet, hint: "\(hit.app) · \(hit.group)", action: .focusWindow(w.id)))
        }
        return out
    }

    /// Commands and titles first, then text inside windows. Windows are read while the bar is
    /// open, and rows that arrive late go below, so the highlighted row never changes place.
    public static func search(_ items: [PaletteItem], windows: [ReadWindow], query: String) -> [PaletteItem] {
        filter(items, query: query) + textRows(windows, query: query)
    }

    /// Moves the highlighted row by `delta`, staying within `count` rows.
    public static func move(_ selection: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(selection + delta, 0), count - 1)
    }

    /// "Rewind to 14:30" or "Rewind to Tue 09:15" for older points.
    public static func rewindTitle(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return "Rewind to \(f.string(from: date))"
    }
}
