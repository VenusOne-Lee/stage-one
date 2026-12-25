import Foundation

/// SO-154: where a newly opened app goes.
public enum NewAppPlacement: String, Codable, Sendable, CaseIterable {
    /// It joins the windows on stage.
    case currentStage
    /// It gets its own group, which takes the stage (default).
    case ownStage
}

/// SO-154: tells a window the user just opened from one that merely appeared, then places it.
///
/// The front app is read when the window is found, which can be before or after macOS activates
/// the app that opened it. So a window from an app that isn't in front joins the stage, where it's
/// visible either way, and is placed again if its app comes to the front moments later.
/// An app that never comes to the front never takes the stage.
public struct WindowArrivals: Sendable {
    public enum Moment: Sendable {
        case normal
        /// A switch is animating: windows are placed again once it ends.
        case switching
        /// A scene is putting windows in place: nothing gets its own stage.
        case restoring
    }

    /// App and name of every window that exists, also when it's minimised or on another Space.
    public private(set) var apps: [UInt32: String] = [:]
    public private(set) var names: [String: String] = [:]
    private var firstSeen: [UInt32: Date] = [:]
    private var launchedAt: [String: Date] = [:]
    /// Windows that joined the stage, and until when their app coming to the front counts as opening them.
    private var waiting: [UInt32: Date] = [:]
    private let quietUntil: Date

    /// Right after Stage One starts, and while login items open, new windows join the stage:
    /// each of those apps activates itself, and the stage would switch over and over.
    public init(startedAt: Date, loggedInAt: Date?) {
        let started = startedAt.addingTimeInterval(2)
        if let loginDone = loggedInAt?.addingTimeInterval(60), startedAt < loginDone {
            quietUntil = max(started, loginDone)
        } else {
            quietUntil = started
        }
    }

    public var isWaiting: Bool { !waiting.isEmpty }

    public mutating func launched(_ app: String, at now: Date) {
        launchedAt = launchedAt.filter { now.timeIntervalSince($0.value) < 10 }
        launchedAt[app] = now
    }

    /// `Desk.sync` with the judgement above. Returns the group to switch to, if any.
    /// `spaceChanged`: the user moved to another Space, whose windows appear without being opened.
    public mutating func sync(_ desk: inout Desk, live: [UInt32], alive: Set<UInt32>,
                              apps seenApps: [UInt32: String], names seenNames: [String: String],
                              front: String?, placement: NewAppPlacement, moment: Moment = .normal,
                              spaceChanged: Bool = false, now: Date) -> UUID? {
        apps.merge(seenApps) { _, new in new }
        names.merge(seenNames) { _, new in new }
        let existing = alive.union(live)
        for id in existing where firstSeen[id] == nil { firstSeen[id] = now }

        let grouped = Set(desk.groups.flatMap(\.windowIDs))
        let new = live.filter { !grouped.contains($0) }
        let travelled = spaceChanged && new.contains { now.timeIntervalSince(firstSeen[$0] ?? now) > 3 }
        let opening = (placement == .ownStage || desk.groups.contains(where: \.isKept)) && moment != .restoring && now >= quietUntil

        waiting = opening ? waiting.filter { $0.value >= now && existing.contains($0.key) } : [:]
        var frontApp: String?
        var again = Set<UInt32>()
        if opening, moment == .normal, let front {
            again = Set(waiting.keys.filter { apps[$0] == front })
            for id in again { waiting[id] = nil }
            if !travelled { frontApp = front }
        }

        let target = desk.sync(liveWindowIDs: live, aliveIDs: alive, apps: apps, names: names,
                               frontApp: frontApp, placement: placement, reconsider: again)

        if opening, !travelled {
            for id in new {
                guard let app = apps[id], app != frontApp else { continue }
                var grace: TimeInterval = moment == .switching ? 2 : 1
                if let launch = launchedAt[app], now.timeIntervalSince(launch) < 10 { grace = 3 }
                waiting[id] = now.addingTimeInterval(grace)
            }
        }
        apps = apps.filter { existing.contains($0.key) }
        firstSeen = firstSeen.filter { existing.contains($0.key) }
        return target
    }
}
