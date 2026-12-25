import Foundation

/// SO-158: a small text log of when Stage One started and stopped, and why. It stays on this
/// Mac. The app reads it at launch, and the watchdog when the app exits, to tell a clean quit
/// from an unexpected one. One line per entry: `2026-12-25T10:00:00Z start 4242 0.2.0 (12)`.
public enum RunLog {
    public enum Kind: String, Sendable {
        case start
        /// A clean stop: windows were already put back.
        case stop
        /// The process went away without a `stop`; written by the watchdog.
        case unexpected
        /// The user answered the watchdog's message about the unexpected exit.
        case told
        case note
    }

    public struct Entry: Equatable, Sendable {
        public var date: Date
        public var kind: Kind
        public var pid: Int32
        public var detail: String

        public init(date: Date = Date(), kind: Kind, pid: Int32, detail: String = "") {
            self.date = date
            self.kind = kind
            self.pid = pid
            self.detail = detail
        }

        public var line: String {
            let flat = detail.split(whereSeparator: \.isNewline).joined(separator: " ")
            let head = "\(date.formatted(.iso8601)) \(kind.rawValue) \(pid)"
            return flat.isEmpty ? head : "\(head) \(flat)"
        }

        public init?(line: String) {
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            guard parts.count >= 3, let date = try? Date.ISO8601FormatStyle().parse(parts[0]),
                  let kind = Kind(rawValue: parts[1]), let pid = Int32(parts[2]) else { return nil }
            self.init(date: date, kind: kind, pid: pid, detail: parts.count > 3 ? parts[3] : "")
        }
    }

    /// How a run ended.
    public enum Ending: Equatable, Sendable {
        /// No record of that run.
        case unknown
        case clean
        /// The Mac itself went down (power loss, a forced restart), so it says nothing about the app.
        case macRestarted
        case unexpected(told: Bool)
    }

    /// Older lines are dropped past this many.
    public static let limit = 200

    public static var file: URL { IPC.supportDirectory.appendingPathComponent("run.log") }

    public static func parse(_ text: String) -> [Entry] {
        text.split(whereSeparator: \.isNewline).compactMap { Entry(line: String($0)) }
    }

    /// How the most recent run ended, for the next launch (before it logs its own start).
    public static func lastEnding(in entries: [Entry], bootedAt: Date?) -> Ending {
        guard let i = entries.lastIndex(where: { $0.kind == .start }) else { return .unknown }
        return ending(ofStartAt: i, in: entries, bootedAt: bootedAt)
    }

    /// How the run with this process id ended, for the watchdog.
    public static func ending(of pid: Int32, in entries: [Entry]) -> Ending {
        guard let i = entries.lastIndex(where: { $0.kind == .start && $0.pid == pid }) else { return .unknown }
        return ending(ofStartAt: i, in: entries, bootedAt: nil)
    }

    private static func ending(ofStartAt index: Int, in entries: [Entry], bootedAt: Date?) -> Ending {
        let start = entries[index]
        let after = entries[(index + 1)...].filter { $0.pid == start.pid }
        if after.contains(where: { $0.kind == .stop }) { return .clean }
        if after.contains(where: { $0.kind == .unexpected }) {
            return .unexpected(told: after.contains { $0.kind == .told })
        }
        if let bootedAt, start.date < bootedAt { return .macRestarted }
        return .unexpected(told: false)
    }

    public static func read(_ url: URL = file) -> [Entry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return parse(String(decoding: data, as: UTF8.self))
    }

    public static func append(_ entry: Entry, to url: URL = file) {
        let kept = (read(url) + [entry]).suffix(limit)
        let text = kept.map(\.line).joined(separator: "\n") + "\n"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url, options: .atomic)
    }
}
