import Foundation

// SO-155: the decisions behind the keyboard shortcuts for groups and windows.

extension Desk {
    /// The group `step` places from the one on stage, in strip order, wrapping round.
    /// Nil when there is no other group.
    public func neighbour(_ step: Int) -> UUID? {
        guard groups.count > 1 else { return nil }
        guard let current = activeIndex else { return groups.first?.id }
        let i = (current + step) % groups.count
        return groups[i < 0 ? i + groups.count : i].id
    }
}

/// Groups in the order they were last on stage, newest first. Removed groups may stay in the
/// list (another Space's groups come back), so lookups say which groups exist now.
public struct StageHistory: Sendable, Equatable {
    private var order: [UUID] = []
    private static let limit = 64

    public init() {}

    public mutating func visit(_ id: UUID) {
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
        if order.count > Self.limit { order.removeLast(order.count - Self.limit) }
    }

    /// The group that was on stage before the current one.
    public func last(in desk: Desk) -> UUID? {
        order.first { id in id != desk.activeID && desk.groups.contains { $0.id == id } }
    }
}

public enum WindowCycle {
    /// The window after the focused one. The ring is in window id order, which is the order
    /// windows opened: stacking order changes with every step, so it would only ever swap two.
    /// `ids` is front first; its first window is the answer when the focus is elsewhere.
    public static func next(in ids: [UInt32], after focused: UInt32?) -> UInt32? {
        guard let focused, ids.contains(focused) else { return ids.first }
        guard ids.count > 1 else { return nil }
        let ring = ids.sorted()
        return ring.first { $0 > focused } ?? ring.first
    }
}
