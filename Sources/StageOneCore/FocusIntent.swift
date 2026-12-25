import Foundation

/// Tells a focus change the user asked for (Dock click, ⌘-Tab, opening a link) from one macOS
/// or Stage One caused. Times are seconds on one clock.
public enum FocusIntent {
    /// How long a cause can explain a focus change.
    static let reach: TimeInterval = 1
    /// How long after Stage One starts macOS may still be handing focus back to the app before it.
    static let launchReach: TimeInterval = 5

    /// - lostAt: when the window or app that had focus closed, quit, hid or was minimised.
    ///   macOS then focuses something else by itself. It can be reported after the focus change.
    /// - askedAt: when Stage One last moved focus itself.
    /// - startedAt: when Stage One started or resumed.
    /// - lastInputAt: the last key press or mouse press before the focus change.
    ///
    /// The change is the user's unless such a cause is near and nothing was pressed since it.
    public static func isDeliberate(focusedAt: TimeInterval, lastInputAt: TimeInterval,
                                    lostAt: TimeInterval?, askedAt: TimeInterval?,
                                    startedAt: TimeInterval? = nil) -> Bool {
        var causes = [lostAt, askedAt].compactMap { $0 }.filter { focusedAt - $0 < reach }
        if let startedAt, focusedAt - startedAt < launchReach { causes.append(startedAt) }
        guard let cause = causes.max() else { return true }
        return lastInputAt > cause
    }
}
