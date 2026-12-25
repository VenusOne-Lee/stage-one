import Foundation

public extension Desk {
    /// Puts a group's windows in real stacking order. Windows missing from `order` keep their
    /// relative order behind the rest. Only for Free groups: in other layouts the order decides
    /// which slot a window takes.
    mutating func restack(_ groupID: UUID, frontToBack order: [UInt32]) {
        guard let i = groups.firstIndex(where: { $0.id == groupID }), groups[i].layout == .free else { return }
        let members = Set(groups[i].windowIDs)
        var seen = Set<UInt32>()
        let front = order.filter { members.contains($0) && seen.insert($0).inserted }
        let stacked = front + groups[i].windowIDs.filter { !seen.contains($0) }
        if stacked != groups[i].windowIDs { groups[i].windowIDs = stacked }
    }

    /// Closes a group and hands its windows to another one. Closing the group on stage brings
    /// out its neighbour. Returns false when there is no other group to take the windows.
    @discardableResult
    mutating func close(_ groupID: UUID) -> Bool {
        guard groups.count > 1, let i = groups.firstIndex(where: { $0.id == groupID }) else { return false }
        let neighbour = groups[i + 1 < groups.count ? i + 1 : i - 1].id
        let stage = activeID.flatMap { id in groups.contains { $0.id == id } ? id : nil }
        let heir = stage == groupID ? neighbour : (stage ?? neighbour)
        remove(groupID, mergingInto: heir)
        activeID = heir
        return true
    }
}
