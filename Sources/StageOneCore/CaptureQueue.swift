import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// SO-157: one capture batch at a time. Windows asked for meanwhile wait for the next batch
/// instead of being dropped, so the picture taken as a group leaves the stage is never lost.
public struct CaptureQueue: Sendable {
    private var running = false
    private var waiting: [UInt32] = []

    public init() {}

    /// Returns the batch to capture now, or nil when there is nothing to start.
    public mutating func add(_ ids: [UInt32]) -> [UInt32]? {
        for id in ids where !waiting.contains(id) { waiting.append(id) }
        return running ? nil : next()
    }

    /// Call when a batch is done; returns the next one, if any.
    public mutating func finish() -> [UInt32]? {
        running = false
        return next()
    }

    private mutating func next() -> [UInt32]? {
        guard !waiting.isEmpty else { return nil }
        defer { waiting = [] }
        running = true
        return waiting
    }
}

/// Sizing and comparing the strip's window pictures.
public enum TilePicture {
    /// The size, in pixels, that covers a strip tile sharply and no more.
    public static func pixels(window: CGSize, tile: CGSize = CGSize(width: 150, height: 96), scale: CGFloat = 2) -> CGSize {
        guard window.width > 0, window.height > 0 else { return CGSize(width: 16, height: 16) }
        let cover = max(tile.width / window.width, tile.height / window.height) * scale
        let s = min(cover, scale, 640 / max(window.width, window.height))
        return CGSize(width: max(16, (window.width * s).rounded()), height: max(16, (window.height * s).rounded()))
    }

    /// A value that changes with the picture, or nil for a fully transparent (blank) one.
    public static func fingerprint(_ data: Data) -> Int? {
        data.withUnsafeBytes { bytes in
            guard bytes.contains(where: { $0 != 0 }) else { return nil }
            var h = Hasher()
            h.combine(bytes: bytes)
            return h.finalize()
        }
    }
}
