import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Names for displays that survive reboots, even when two monitors report the same
/// vendor, model and serial (common: many monitors report serial 0).
///
/// The first of a set of twins keeps the plain "vendor-model-serial" id, which is what scenes,
/// pins and rules already store. Further twins get "#2", "#3"... Which physical monitor holds
/// which slot is remembered by the display's system UUID, so a twin keeps its name when the
/// other one is unplugged.
public enum DisplayIdentity {
    public struct Connected: Sendable {
        public var base: String
        public var uuid: String?
        public var origin: CGPoint

        public init(base: String, uuid: String?, origin: CGPoint) {
            self.base = base; self.uuid = uuid; self.origin = origin
        }
    }

    /// One id per connected display, in the same order. `slots` holds the UUIDs seen for each base id.
    public static func assign(_ connected: [Connected], slots: inout [String: [String]]) -> [String] {
        var ids = connected.map(\.base)
        for base in Set(ids) {
            // Left to right, so twins seen for the first time are named predictably.
            let twins = connected.indices.filter { connected[$0].base == base }.sorted {
                let a = connected[$0].origin, b = connected[$1].origin
                return a.x != b.x ? a.x < b.x : a.y < b.y
            }
            var known = slots[base] ?? []
            var keys: [Int: String] = [:]
            var used = Set<String>()
            for i in twins {
                let uuid = connected[i].uuid ?? "unknown"
                var key = uuid, n = 2
                while used.contains(key) { key = "\(uuid)/\(n)"; n += 1 }
                used.insert(key)
                keys[i] = key
            }
            var taken: [Int: Int] = [:]   // slot → display
            for i in twins {
                if let key = keys[i], let slot = known.firstIndex(of: key), taken[slot] == nil { taken[slot] = i }
            }
            let placed = Set(taken.values)
            for i in twins where !placed.contains(i) {
                guard let key = keys[i] else { continue }
                // A UUID can change with the port: reuse the slot of a monitor that isn't connected.
                if let free = known.indices.first(where: { taken[$0] == nil }) {
                    known[free] = key
                    taken[free] = i
                } else {
                    known.append(key)
                    taken[known.count - 1] = i
                }
            }
            for (slot, i) in taken { ids[i] = slot == 0 ? base : "\(base)#\(slot + 1)" }
            slots[base] = known
        }
        return ids
    }
}
