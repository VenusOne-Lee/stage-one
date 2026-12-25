import Foundation

/// SO-157: what VoiceOver says for a tile in the strip.
public enum StripSpeech {
    /// For example "Client work, stage 2, 3 windows: Safari, Notes".
    /// `apps` has one name per window, front first.
    public static func label(name: String, number: Int, apps: [String], fullScreen: Bool = false) -> String {
        var parts = [name, "stage \(number)"]
        if apps.isEmpty {
            parts.append("empty")
        } else {
            var seen = Set<String>()
            let unique = apps.filter { seen.insert($0).inserted }
            var names = unique.prefix(4).joined(separator: ", ")
            if unique.count > 4 { names += " and \(unique.count - 4) more" }
            parts.append("\(apps.count) window\(apps.count == 1 ? "" : "s"): \(names)")
        }
        if fullScreen { parts.append("full screen") }
        return parts.joined(separator: ", ")
    }
}
