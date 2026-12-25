import Foundation

/// SO-160: putting apps together on purpose, and keeping them together.
///
/// A group the user built out of two or more apps is "kept": it remembers those apps in
/// `StageGroup.apps`. When one quits and is opened again its window goes back to that group, the
/// group stays when its last window closes, and tidying leaves it alone.
extension StageGroup {
    /// Two or more apps were put together here by the user.
    public var isKept: Bool { (apps?.count ?? 0) > 1 }

    public func keeps(_ app: String) -> Bool { isKept && apps?.contains(app) == true }
}

extension Desk {
    /// Group names built from app names: "Mail", "Mail + Notes", "Mail + Notes + 2 more".
    public static func suggestedName(for appNames: [String]) -> String {
        switch appNames.count {
        case 0: return "New group"
        case 1...3: return appNames.joined(separator: " + ")
        default: return appNames.prefix(2).joined(separator: " + ") + " + \(appNames.count - 2) more"
        }
    }

    /// The user moved windows into a group. Unlike `move`, which only changes where windows are,
    /// this also updates what groups remember. `apps` maps window ids to bundle ids.
    /// A group left without windows goes away once it's off stage, unless it is kept.
    public mutating func gather(_ ids: [UInt32], into groupID: UUID, apps: [UInt32: String]) {
        guard let target = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let moving = ids.filter { !groups[target].windowIDs.contains($0) }
        guard !moving.isEmpty else { return }
        for i in groups.indices where i != target {
            let before = groups[i].windowIDs.count
            groups[i].windowIDs.removeAll { moving.contains($0) }
            if groups[i].windowIDs.isEmpty, before > 0 { groups[i].emptied = true }
        }
        groups[target].windowIDs.insert(contentsOf: moving, at: 0)
        groups[target].emptied = nil
        remember(groups[target].windowIDs.compactMap { apps[$0] }, in: groupID, apps: apps)
        dropEmptied()
    }

    /// Adds apps to what a group remembers. An app has one home: groups that no longer hold a
    /// window of it forget it.
    private mutating func remember(_ added: [String], in groupID: UUID, apps: [UInt32: String]) {
        for i in groups.indices {
            var known = groups[i].apps ?? []
            if groups[i].id == groupID {
                for app in added where !known.contains(app) { known.append(app) }
            } else {
                let held = Set(groups[i].windowIDs.compactMap { apps[$0] })
                known.removeAll { added.contains($0) && !held.contains($0) }
            }
            groups[i].apps = known.count > 1 ? known : nil
        }
    }

    /// Groups that lost their last window go away, except the one on stage and kept ones.
    public mutating func dropEmptied() {
        groups.removeAll { $0.emptied == true && !$0.isKept && $0.id != activeID }
    }

    /// Joins two groups. `target` keeps its name, colour and layout, and takes the stage if the
    /// other one had it.
    public mutating func combine(_ groupID: UUID, into target: UUID, apps: [UInt32: String]) {
        guard groupID != target, let g = groups.first(where: { $0.id == groupID }),
              groups.contains(where: { $0.id == target }) else { return }
        gather(g.windowIDs, into: target, apps: apps)
        groups.removeAll { $0.id == groupID }
        remember(g.apps ?? [], in: target, apps: apps)
        if activeID == groupID { activeID = target }
    }

    /// Makes a group out of `chosen` apps with all their windows, or changes the apps of an
    /// existing one. There, apps already in it keep the windows they have elsewhere, and an app
    /// that is no longer chosen moves out to its own group. Returns the group.
    @discardableResult
    public mutating func setApps(_ chosen: [String], name: String? = nil, of existing: UUID? = nil,
                                 apps: [UInt32: String], names: [String: String]) -> UUID? {
        guard !chosen.isEmpty else { return nil }
        let title = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id: UUID
        var present = Set<String>()
        if let existing {
            guard let i = groups.firstIndex(where: { $0.id == existing }) else { return nil }
            id = existing
            present = Set(groups[i].windowIDs.compactMap { apps[$0] })
            for app in Self.ordered(groups[i].windowIDs.compactMap { apps[$0] }) where !chosen.contains(app) {
                let leaving = groups.first { $0.id == id }?.windowIDs.filter { apps[$0] == app } ?? []
                let own = addGroup(named: names[app] ?? app).id
                gather(leaving, into: own, apps: apps)
            }
            if let j = groups.firstIndex(where: { $0.id == id }) { groups[j].apps?.removeAll { !chosen.contains($0) } }
        } else {
            id = addGroup(named: Self.suggestedName(for: chosen.map { names[$0] ?? $0 })).id
        }
        let joining = groups.filter { $0.id != id }.flatMap(\.windowIDs).filter {
            guard let app = apps[$0] else { return false }
            return chosen.contains(app) && !present.contains(app)
        }
        gather(joining, into: id, apps: apps)
        remember(chosen, in: id, apps: apps)
        // In the order they were picked, which is also the order of the tile's icons.
        if chosen.count > 1, let i = groups.firstIndex(where: { $0.id == id }) { groups[i].apps = Self.ordered(chosen) }
        dropEmptied()
        if !title.isEmpty { rename(id, to: title) }
        return id
    }

    /// One group per app, at most `maxGroups` of them. Kept groups stay as they are.
    public func tidied(apps: [UInt32: String], names: [String: String], maxGroups: Int = 12) -> Desk {
        let front = active?.windowIDs.first
        var d = Desk(groups: groups.filter(\.isKept), activeID: activeID)
        let kept = d.groups.count
        let loose = groups.filter { !$0.isKept }.flatMap(\.windowIDs)
        for app in Self.ordered(loose.map { apps[$0] ?? "" }) {
            let windows = loose.filter { (apps[$0] ?? "") == app }
            if d.groups.count - kept < maxGroups {
                d.addGroup(named: names[app] ?? (app.isEmpty ? "Other" : app), windowIDs: windows)
            } else {
                d.groups[d.groups.count - 1].windowIDs += windows
                d.groups[d.groups.count - 1].name = "More"
            }
        }
        if d.groups.isEmpty { d.addGroup(named: "Desk") }
        if d.active == nil { d.activeID = front.flatMap { d.group(containing: $0)?.id } ?? d.groups.first?.id }
        return d
    }

    /// This desk after an Undo back to `earlier`: windows closed since are left out, and those
    /// opened since stay on stage.
    public func undone(to earlier: Desk) -> Desk {
        var d = earlier
        let open = Set(groups.flatMap(\.windowIDs))
        for i in d.groups.indices { d.groups[i].windowIDs.removeAll { !open.contains($0) } }
        let known = Set(d.groups.flatMap(\.windowIDs))
        let later = groups.flatMap(\.windowIDs).filter { !known.contains($0) }
        if let i = d.activeIndex ?? d.groups.indices.first { d.groups[i].windowIDs.insert(contentsOf: later, at: 0) }
        return d
    }

    /// Where a window of `app` belongs because the user keeps that app there. A group that has one
    /// of its windows comes first.
    func keeper(of app: String, apps: [UInt32: String]) -> Int? {
        let keepers = groups.indices.filter { groups[$0].keeps(app) }
        return keepers.first { i in groups[i].windowIDs.contains { apps[$0] == app } } ?? keepers.first
    }

    private static func ordered(_ apps: [String]) -> [String] {
        var seen = Set<String>()
        return apps.filter { seen.insert($0).inserted }
    }
}
