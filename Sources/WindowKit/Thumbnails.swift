import AppKit
import Combine
import ScreenCaptureKit
import StageOneCore

/// One window's picture. Each preview observes only its own, so a new picture redraws one tile.
@MainActor
public final class Thumbnail: ObservableObject {
    @Published public fileprivate(set) var image: NSImage?
    fileprivate var fingerprint: Int?
}

/// Window thumbnails from ScreenCaptureKit, sized for the strip's tiles.
///
/// Uses desktop-independent window filters, so parked (off-screen) and covered windows
/// still capture. Without Screen Recording access it returns nothing and the strip
/// falls back to app icon tiles. A failed or blank capture keeps the last picture.
@MainActor
public final class Thumbnails {
    private var slots: [CGWindowID: Thumbnail] = [:]
    private var queue = CaptureQueue()
    /// True while the displays sleep or the user session is switched out (SO-130):
    /// nothing is visible, so capturing would only burn CPU.
    public private(set) var isSuspended = false
    private var tokens: [NSObjectProtocol] = []

    public init() {
        let nc = NSWorkspace.shared.notificationCenter
        let pairs: [(Notification.Name, Bool)] = [
            (NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false),
            (NSWorkspace.sessionDidResignActiveNotification, true), (NSWorkspace.sessionDidBecomeActiveNotification, false),
        ]
        for (name, suspended) in pairs {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isSuspended = suspended }
            })
        }
    }

    public func thumbnail(for id: CGWindowID) -> Thumbnail {
        if let slot = slots[id] { return slot }
        let slot = Thumbnail()
        slots[id] = slot
        return slot
    }

    /// Drops the pictures of windows that no longer exist.
    public func forget(allBut alive: Set<CGWindowID>) {
        slots = slots.filter { alive.contains($0.key) }
    }

    /// Captures the given windows. Safe to call often: calls during a capture join the next batch.
    public func capture(_ ids: [CGWindowID]) {
        guard !ids.isEmpty, !isSuspended, CGPreflightScreenCaptureAccess(), let first = queue.add(ids) else { return }
        Task { [weak self] in
            var batch: [CGWindowID]? = first
            while let ids = batch {
                let shots = await Self.grab(ids: ids) { TilePicture.pixels(window: $0) }
                guard let self else { return }
                self.store(shots)
                batch = self.queue.finish()
            }
        }
    }

    private func store(_ shots: [Shot]) {
        for shot in shots {
            let slot = thumbnail(for: shot.id)
            if let new = shot.fingerprint, new == slot.fingerprint { continue }
            slot.fingerprint = shot.fingerprint
            slot.image = NSImage(cgImage: shot.image, size: NSSize(width: shot.image.width, height: shot.image.height))
        }
    }

    public struct Captured: @unchecked Sendable { public var images: [CGWindowID: CGImage] = [:] }

    /// SO-141: full-size pictures for Stageshot, about `pixelWidth` pixels wide. Empty without Screen Recording.
    public nonisolated static func capture(ids: [CGWindowID], pixelWidth: CGFloat = 1280) async -> Captured {
        var out = Captured()
        guard !ids.isEmpty, CGPreflightScreenCaptureAccess() else { return out }
        let shots = await grab(ids: ids) { size in
            let scale = size.width > 0 ? pixelWidth / size.width : 1
            return CGSize(width: size.width * scale, height: size.height * scale)
        }
        for shot in shots { out.images[shot.id] = shot.image }
        return out
    }

    private struct Shot: @unchecked Sendable {
        let id: CGWindowID
        let image: CGImage
        let fingerprint: Int?
    }

    /// One window ready to capture. Built once and never changed, so it can cross tasks.
    private struct Request: @unchecked Sendable {
        let id: CGWindowID
        let filter: SCContentFilter
        let config: SCStreamConfiguration

        func take() async -> Shot? {
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
            guard let bytes = image.dataProvider?.data else { return Shot(id: id, image: image, fingerprint: nil) }
            guard let fingerprint = TilePicture.fingerprint(bytes as Data) else { return nil }
            return Shot(id: id, image: image, fingerprint: fingerprint)
        }
    }

    /// Captures up to four windows at a time.
    private nonisolated static func grab(ids: [CGWindowID], pixels: @Sendable (CGSize) -> CGSize) async -> [Shot] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return [] }
        let wanted = Set(ids)
        var requests: [Request] = []
        for w in content.windows where wanted.contains(w.windowID) {
            let size = pixels(w.frame.size)
            let config = SCStreamConfiguration()
            config.width = max(16, Int(size.width))
            config.height = max(16, Int(size.height))
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            requests.append(Request(id: w.windowID, filter: SCContentFilter(desktopIndependentWindow: w), config: config))
        }
        let all = requests
        return await withTaskGroup(of: Shot?.self) { group in
            var shots: [Shot] = []
            var index = 0
            while index < min(4, all.count) {
                let request = all[index]
                group.addTask { await request.take() }
                index += 1
            }
            while let shot = await group.next() {
                if let shot { shots.append(shot) }
                if index < all.count {
                    let request = all[index]
                    group.addTask { await request.take() }
                    index += 1
                }
            }
            return shots
        }
    }
}
