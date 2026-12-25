/// An ordered list of closures that features add to, one per call site.
///
/// Services add their hook each time they are installed, and Pause and Resume install them
/// again. A hook added from the same line of code replaces the earlier one, so any number of
/// pauses leaves one of each. (Adding different hooks in a loop from one line keeps the last.)
public struct HookList<Hook> {
    private struct Site: Equatable {
        var file: String
        var line: Int
        var column: Int
    }

    private var hooks: [(site: Site, hook: Hook)] = []

    public init() {}

    public var count: Int { hooks.count }

    public mutating func append(file: String = #fileID, line: Int = #line, column: Int = #column, _ hook: Hook) {
        let site = Site(file: file, line: line, column: column)
        if let i = hooks.firstIndex(where: { $0.site == site }) {
            hooks[i].hook = hook
        } else {
            hooks.append((site: site, hook: hook))
        }
    }

    public func forEach(_ body: (Hook) -> Void) {
        for h in hooks { body(h.hook) }
    }
}
