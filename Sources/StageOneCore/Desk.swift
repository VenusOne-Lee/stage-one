import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A window as the core sees it: everything needed to save, match and place it.
public struct WindowSnapshot: Codable, Sendable, Equatable {
    /// Runtime id (CGWindowID). Not stable across launches; never matched on its own.
    public var windowID: UInt32
    public var pid: Int32
    public var bundleID: String
    public var appName: String
    public var title: String
    public var document: String?
    public var frame: CGRect
    public var displayID: String

    public init(windowID: UInt32, pid: Int32, bundleID: String, appName: String, title: String,
                document: String? = nil, frame: CGRect, displayID: String) {
        self.windowID = windowID
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.document = document
        self.frame = frame
        self.displayID = displayID
    }
}

/// The group palette. Orange first; deliberately no greens.
public enum GroupColor {
    public static let palette = ["#ef6f2e", "#3b63e0", "#f2b33d", "#e0503d", "#8a5cd6", "#d6457f", "#2f8fd8", "#b9bcc7"]
    public static func next(after used: [String]) -> String {
        palette.first { !used.contains($0) } ?? palette[used.count % palette.count]
    }
}

public struct StageGroup: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var color: String
    public var layout: LayoutKind
    public var displayID: String?
    /// Window ids in stacking order, front first.
    public var windowIDs: [UInt32]
    /// SO-160: bundle ids of the apps the user put together here, open or not. Nil for groups that
    /// hold one app or came about by themselves.
    public var apps: [String]?
    /// Set when the group's last window closed while it was on stage: it goes away once it leaves
    /// the stage. Unlike an empty group made by hand, which stays.
    var emptied: Bool?

    public init(id: UUID = UUID(), name: String, color: String = GroupColor.palette[0],
                layout: LayoutKind = .free, displayID: String? = nil, windowIDs: [UInt32] = [], apps: [String]? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.layout = layout
        self.displayID = displayID
        self.windowIDs = windowIDs
        self.apps = apps
    }
}

/// Groups plus which one is on stage. Pure value type; the app owns one and mutates it.
public struct Desk: Codable, Sendable, Equatable {
    /// Names Stage One gives groups that hold no app yet.
    private static let placeholderNames: Set<String> = ["Desk", "New group"]

    public var groups: [StageGroup]
    public var activeID: UUID?

    public init(groups: [StageGroup] = [], activeID: UUID? = nil) {
        self.groups = groups
        self.activeID = activeID ?? groups.first?.id
    }

    public var active: StageGroup? { groups.first { $0.id == activeID } }
    public var activeIndex: Int? { groups.firstIndex { $0.id == activeID } }
    /// Groups shown in the strip: everything except the one on stage.
    public var stripGroups: [StageGroup] { groups.filter { $0.id != activeID } }

    public func group(containing windowID: UInt32) -> StageGroup? {
        groups.first { $0.windowIDs.contains(windowID) }
    }

    public func group(named query: String) -> StageGroup? {
        if let n = Int(query), n >= 1, n <= groups.count { return groups[n - 1] }
        let q = query.lowercased()
        return groups.first { $0.name.lowercased() == q } ?? groups.first { $0.name.lowercased().hasPrefix(q) }
    }

    @discardableResult
    public mutating func addGroup(named name: String, windowIDs: [UInt32] = []) -> StageGroup {
        for i in groups.indices { groups[i].windowIDs.removeAll { windowIDs.contains($0) } }
        let g = StageGroup(name: name, color: GroupColor.next(after: groups.map(\.color)), windowIDs: windowIDs)
        groups.append(g)
        if activeID == nil { activeID = g.id }
        return g
    }

    /// Moves a window into a group (removing it from any other group). Does nothing when the
    /// group is gone, so an old Undo can't leave the window in no group.
    public mutating func move(windowID: UInt32, to groupID: UUID) {
        guard groups.contains(where: { $0.id == groupID }) else { return }
        for i in groups.indices { groups[i].windowIDs.removeAll { $0 == windowID } }
        if let i = groups.firstIndex(where: { $0.id == groupID }) { groups[i].windowIDs.insert(windowID, at: 0) }
    }

    /// Adds unknown windows to the active group (new windows open on stage) and drops closed ones.
    /// `aliveIDs` (SO-014) are windows that still exist but can't be managed right now, such as
    /// windows on another Space or in native full screen: they keep their group.
    public mutating func sync(liveWindowIDs: [UInt32], aliveIDs: Set<UInt32> = []) {
        sync(liveWindowIDs: liveWindowIDs, aliveIDs: aliveIDs, apps: [:])
    }

    /// Drops closed windows and places new ones:
    /// - A group whose last window closed goes away (the active one stays until it leaves the stage,
    ///   so the stage has a home). A group named after an app that left takes the name of one still there.
    /// - A new window joins the stage when the stage already shows its app, or when it comes
    ///   from a background app (nothing jumps away from what the user is doing).
    /// - With `.ownStage`, a new window from the app the user is in (`frontApp`) joins the group that
    ///   already holds that app, or a new group named after it (`names`). That group's id is returned:
    ///   the caller switches to it. With `.currentStage` it joins the stage like any other.
    /// - Either way, an app the user keeps in a group (SO-160) goes back to that group.
    /// `reconsider` are windows already on stage to place again, because their app turned out to be
    /// the one the user is in. Without `apps` every new window joins the stage.
    @discardableResult
    public mutating func sync(liveWindowIDs: [UInt32], aliveIDs: Set<UInt32> = [], apps: [UInt32: String],
                              names: [String: String] = [:], frontApp: String? = nil,
                              placement: NewAppPlacement = .ownStage, reconsider: Set<UInt32> = []) -> UUID? {
        if active == nil { activeID = groups.first?.id }
        let live = Set(liveWindowIDs).union(aliveIDs)
        for i in groups.indices {
            let closed = groups[i].windowIDs.filter { !live.contains($0) }
            groups[i].windowIDs.removeAll { !live.contains($0) }
            if !groups[i].windowIDs.isEmpty {
                groups[i].emptied = nil
                renameGroup(at: i, afterClosing: closed, apps: apps, names: names)
            } else if !closed.isEmpty {
                groups[i].emptied = true
            }
        }
        groups.removeAll { $0.emptied == true && !$0.isKept && $0.id != activeID }

        // A stage that holds nothing else is already the window's own.
        let again = reconsider.intersection(liveWindowIDs)
        if let i = activeIndex, groups[i].windowIDs.contains(where: { !again.contains($0) }) {
            groups[i].windowIDs.removeAll { again.contains($0) }
        }

        let known = Set(groups.flatMap(\.windowIDs))
        let new = liveWindowIDs.filter { !known.contains($0) }
        guard !new.isEmpty else { return nil }
        if groups.isEmpty { addGroup(named: "Desk") }
        let target = activeIndex ?? 0
        let stageWasEmpty = groups[target].windowIDs.isEmpty
        var onStage = Set(groups[target].windowIDs.compactMap { apps[$0] })
        var toStage: [UInt32] = []
        var activate: UUID?
        // Back to front, so inserting each at the front keeps their stacking order.
        for id in new.reversed() {
            guard let app = apps[id], app == frontApp, !onStage.contains(app), !groups[target].keeps(app) else {
                toStage.insert(id, at: 0)
                continue
            }
            // SO-160: an app the user keeps in a group goes back there, whatever the setting.
            if let i = keeper(of: app, apps: apps) {
                groups[i].windowIDs.insert(id, at: 0)
                groups[i].emptied = nil
                activate = groups[i].id
            } else if placement == .currentStage {
                toStage.insert(id, at: 0)
            } else if let i = homeIndex(of: app, apps: apps, names: names) {
                groups[i].windowIDs.insert(id, at: 0)
                activate = groups[i].id
            } else if groups[target].windowIDs.isEmpty, !groups[target].isKept {
                groups[target].windowIDs.insert(id, at: 0)
                onStage.insert(app)
            } else {
                activate = addGroup(named: names[app] ?? app, windowIDs: [id]).id
            }
        }
        groups[target].windowIDs.insert(contentsOf: toStage, at: 0)
        if let first = groups[target].windowIDs.first {
            groups[target].emptied = nil
            // A refilled stage takes its new app's name, unless the user named it.
            let old = groups[target].name
            if stageWasEmpty, !groups[target].isKept, Self.placeholderNames.contains(old) || names.values.contains(old),
               let app = apps[first], let name = names[app] {
                groups[target].name = name
            }
        }
        return activate == activeID ? nil : activate
    }

    /// The group that holds an app's windows. When several do, the one named after the app wins.
    private func homeIndex(of app: String, apps: [UInt32: String], names: [String: String]) -> Int? {
        let holders = groups.indices.filter { i in groups[i].windowIDs.contains { apps[$0] == app } }
        return holders.first { groups[$0].name == names[app] } ?? holders.first
    }

    /// "Mail" with Mail's last window closed and Notes still in it becomes "Notes".
    private mutating func renameGroup(at i: Int, afterClosing closed: [UInt32], apps: [UInt32: String], names: [String: String]) {
        guard !groups[i].isKept else { return }
        let current = groups[i].name
        let remaining = groups[i].windowIDs.compactMap { apps[$0] }
        let ownerLeft = closed.contains { id in
            guard let app = apps[id] else { return false }
            return names[app] == current && !remaining.contains(app)
        }
        if ownerLeft, let name = remaining.compactMap({ names[$0] }).first { groups[i].name = name }
    }

    /// Removes groups with no windows, except the one on stage. Used at launch, where an empty
    /// group left from the last session has nothing to show.
    public mutating func dropEmptyGroups() {
        groups.removeAll { $0.windowIDs.isEmpty && !$0.isKept && $0.id != activeID }
    }

    public mutating func rename(_ id: UUID, to name: String) {
        if let i = groups.firstIndex(where: { $0.id == id }) { groups[i].name = name }
    }

    /// Removes a group; its windows join `target`, or the stage. When the group on stage is removed,
    /// the group its windows join takes the stage, so they stay in front of the user.
    /// The last group can't be removed: its windows would belong nowhere.
    public mutating func remove(_ id: UUID, mergingInto target: UUID? = nil) {
        guard groups.count > 1, let i = groups.firstIndex(where: { $0.id == id }) else { return }
        let gone = groups.remove(at: i)
        let destination = target ?? activeID
        let j = groups.firstIndex { $0.id == destination } ?? 0
        if activeID == id {
            groups[j].windowIDs.insert(contentsOf: gone.windowIDs, at: 0)
            activeID = groups[j].id
        } else {
            groups[j].windowIDs += gone.windowIDs
        }
    }

    public mutating func reorder(from: Int, to: Int) {
        guard groups.indices.contains(from) else { return }
        let g = groups.remove(at: from)
        groups.insert(g, at: max(0, min(to, groups.count)))
    }
}
