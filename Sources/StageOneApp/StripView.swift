import AppKit
import SwiftUI
import StageOneCore
import WindowKit

/// The strip: stacked, tilted previews of each off-stage group (SO-020).
struct StripView: View {
    @ObservedObject var model: StripModel
    @ObservedObject var controller: StageController
    @ObservedObject var prefs: Preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let searching = controller.desk.groups.count > StripSearch.threshold && model.size == .full
        // A double-clicked label is already on stage; its tile stays while the name is edited.
        let shown = controller.desk.groups.filter { $0.id != controller.desk.activeID || $0.id == model.renaming }
        let groups = searching
            ? StripSearch.filter(shown, query: model.query, apps: { controller.appNames(of: $0) })
            : shown
        let openFirst: () -> Void = { if let g = groups.first { model.query = ""; StripManager.shared.open(g.id) } }
        let vertical = model.edge.isVertical
        // SO-024: any number of groups; the strip scrolls past the visible slots.
        Group {
            if controller.inventory.accessBroken {
                // Without working Accessibility the groups would all read "Empty"; say why instead.
                AccessCard().padding(12)
            } else if vertical {
                VStack(spacing: 8) {
                    if searching { StripSearchField(text: $model.query, openFirst: openFirst).padding(.horizontal, 12).padding(.top, 8) }
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: model.size == .compact ? 10 : 14) { tiles(groups) }
                            .padding(.top, searching ? 4 : 8)
                            .padding(.bottom, 12)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    if searching { StripSearchField(text: $model.query, openFirst: openFirst).frame(width: 150).padding(.leading, 12) }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) { tiles(groups) }
                            .padding(.horizontal, 12)
                            .frame(maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Window groups")
        .coordinateSpace(name: "strip")
        .onPreferenceChange(TileFrameKey.self) { [model] frames in
            MainActor.assumeIsolated { model.tileFrames = frames }
        }
        .onPreferenceChange(NewSlotFrameKey.self) { [model] f in
            MainActor.assumeIsolated { model.newSlotFrame = f }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86), value: groups.map(\.id))
    }

    @ViewBuilder
    private func tiles(_ groups: [StageGroup]) -> some View {
        ForEach(groups) { g in
            let index = (controller.desk.groups.firstIndex { $0.id == g.id } ?? 0) + 1
            Group {
                if model.size == .compact {
                    CompactTile(group: g, number: index, controller: controller, model: model)
                } else {
                    GroupTile(group: g, number: index, edge: model.edge, controller: controller, model: model)
                }
            }
            .background(GeometryReader { geo in
                Color.clear.preference(key: TileFrameKey.self, value: [g.id: geo.frame(in: .named("strip"))])
            })
            .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.scale(scale: 0.8).combined(with: .opacity))
        }
        if groups.isEmpty, controller.desk.groups.count > StripSearch.threshold {
            Text("No groups match")
                .font(.system(size: 11.5)).foregroundStyle(Theme.ink)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(GlassBack(shape: Capsule()))
        }
        NewGroupSlot(model: model)
    }
}

/// Shown in place of the groups when macOS refuses Accessibility calls (usually right after
/// an update replaced the app, so the old permission no longer matches).
struct AccessCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stage One can't see your windows")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
            Text("macOS stopped honouring Stage One's Accessibility permission, which happens after an update. Repair clears the old entry, then drag Stage One back in with the tile that appears.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Button("Repair access") {
                // The stale row is what blocks a fresh grant, so clear it before opening Settings.
                Permissions.resetStaleGrants()
                AccessibilityGuide.shared.show()
            }
            .buttonStyle(StageButtonStyle(kind: .spot))
        }
        .padding(12)
        .frame(maxWidth: 200, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.glass))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
    }
}

/// One group: a stack of up to three previews tilted toward the stage, with its label.
struct GroupTile: View {
    let group: StageGroup
    let number: Int
    let edge: ScreenEdge
    @ObservedObject var controller: StageController
    @ObservedObject var model: StripModel
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let windows = controller.windows(of: group)
        let pressed = model.pressed == group.id
        let scale: CGFloat = pressed && !reduceMotion ? 0.97 : 1
        VStack(spacing: 6) {
            stack(windows)
                .accessibilityHidden(true)
            label
        }
        .frame(width: 180)
        .background(TileBack(pressed: pressed, hover: hover && reduceMotion))
        .scaleEffect(scale)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { hover = h } }
        .onTapGesture { StripManager.shared.open(group.id, add: NSEvent.modifierFlags.contains(.option)) }
        .contextMenu { GroupMenu(group: group, controller: controller, rename: { model.renaming = group.id }) }
        .help("\(group.name) · ⌥-click to add to the stage")
        .modifier(GroupAccess(group: group, label: controller.spokenLabel(group, number: number),
                              renaming: model.renaming == group.id, controller: controller, model: model))
        .tileDragAndDrop(group, model: model, controller: controller)
    }

    private func stack(_ windows: [TrackedWindow]) -> some View {
        let lifted = hover && !reduceMotion
        let shift: CGFloat = lifted ? 5 * sideSign : 0
        return ZStack {
            ForEach(Array(windows.prefix(3).enumerated().reversed()), id: \.element.id) { i, w in
                WindowPreview(window: w, thumbnail: controller.thumbnails.thumbnail(for: w.id))
                    .frame(width: 150, height: 96)
                    .offset(x: CGFloat(i) * 7 * sideSign, y: CGFloat(i) * -5)
                    .scaleEffect(1 - CGFloat(i) * 0.06)
            }
            if windows.isEmpty {
                RoundedRectangle(cornerRadius: 8).fill(Color(hex: 0xfffcf9, alpha: 0.94)).frame(width: 150, height: 96)
                    .overlay(Text("Empty").font(.caption).foregroundStyle(Theme.ink2))
            }
        }
        .rotation3DEffect(.degrees(lifted ? 14 : 24), axis: tiltAxis, anchor: tiltAnchor, perspective: 0.6)
        .offset(x: edge.isVertical ? shift : 0, y: edge.isVertical ? 0 : shift)
        .overlay(alignment: .topLeading) {
            if (model.showNumbers || hover) && number <= 9 { NumberBadge(number: number) }
        }
        .overlay(alignment: .bottomTrailing) {
            if controller.hasFullscreen(group) { FullscreenBadge() }
        }
        .overlay {
            if model.dropTarget == group.id {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Theme.spot, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(-6)
            }
        }
    }

    private var label: some View {
        HStack(spacing: 4) {
            ForEach(Array(controller.appIcons(of: group).enumerated()), id: \.offset) { _, icon in
                Image(nsImage: icon).resizable().frame(width: 16, height: 16).accessibilityHidden(true)
            }
            if model.renaming == group.id {
                RenameField(group: group, controller: controller, model: model).frame(maxWidth: 120)
            } else {
                Text(group.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(GlassBack(shape: Capsule()))
        .contentShape(Capsule())
        // A single tap, so the click acts at once; StripPanel turns a second one into a rename.
        .onTapGesture {
            guard model.renaming != group.id else { return }
            StripManager.shared.open(group.id, add: NSEvent.modifierFlags.contains(.option), onLabel: true)
        }
    }

    /// +1 when the stage is to the right/bottom of the strip.
    private var sideSign: CGFloat { (edge == .left || edge == .top) ? 1 : -1 }
    private var tiltAxis: (x: CGFloat, y: CGFloat, z: CGFloat) { edge.isVertical ? (0, 1, 0) : (1, 0, 0) }
    private var tiltAnchor: UnitPoint {
        switch edge {
        case .left: return .leading
        case .right: return .trailing
        case .top: return .top
        case .bottom: return .bottom
        }
    }
}

/// Glass behind strip text. Solid with Reduce Transparency or Increase Contrast, and the latter adds an edge.
struct GlassBack<S: InsettableShape>: View {
    let shape: S
    var fill: Color = Theme.glass
    var highlighted = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let solid = reduceTransparency || contrast == .increased
        shape.fill(highlighted ? Theme.spotSoft : solid ? Color(hex: 0xfffcf9) : fill)
            .overlay(shape.strokeBorder(contrast == .increased ? Theme.ink2 : Color.clear))
    }
}

/// Behind a whole tile. macOS sends clicks on see-through parts of a window (alpha under 0.05)
/// to whatever is below it, so the gaps in a tile need this faint fill to be clickable.
private struct TileBack: View {
    let pressed: Bool
    let hover: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(pressed ? 0.4 : hover ? 0.25 : 0.06))
    }
}

/// Edits a group's name in its tile. Return or clicking away saves; Esc cancels.
private struct RenameField: View {
    let group: StageGroup
    let controller: StageController
    let model: StripModel
    @State private var draft: String
    @State private var done = false
    @FocusState private var focused: Bool

    init(group: StageGroup, controller: StageController, model: StripModel) {
        self.group = group
        self.controller = controller
        self.model = model
        _draft = State(initialValue: group.name)
    }

    var body: some View {
        TextField("Group name", text: $draft)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11, weight: .semibold))
            .focused($focused)
            .onSubmit {
                finish(save: true)
                StripManager.shared.releaseKeyboard()
            }
            .onExitCommand {
                finish(save: false)
                StripManager.shared.releaseKeyboard()
            }
            .onChange(of: focused) { _, now in if !now { finish(save: true) } }
            .onDisappear { finish(save: true) }
            .task {
                StripManager.shared.takeKeyboard()
                focused = true
            }
    }

    private func finish(save: Bool) {
        guard !done else { return }
        done = true
        if save, draft != group.name { controller.rename(group.id, to: draft) }
        if model.renaming == group.id { model.renaming = nil }
    }
}

/// VoiceOver sees a tile as one button; while renaming it opens up so the field can be reached.
private struct GroupAccess: ViewModifier {
    let group: StageGroup
    let label: String
    let renaming: Bool
    let controller: StageController
    let model: StripModel

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: renaming ? .contain : .ignore)
            .accessibilityLabel(label)
            .accessibilityHint("Brings this group on stage")
            .accessibilityAddTraits(renaming ? [] : .isButton)
            .accessibilityAction { StripManager.shared.open(group.id) }
            .accessibilityAction(named: "Add to stage") { StripManager.shared.open(group.id, add: true) }
            .accessibilityAction(named: "Rename") { model.renaming = group.id }
            .accessibilityAction(named: "Close group") { controller.closeGroup(group.id) }
    }
}

private extension StageController {
    func spokenLabel(_ group: StageGroup, number: Int) -> String {
        StripSpeech.label(name: group.name, number: number, apps: windows(of: group).map { $0.snapshot.appName },
                          fullScreen: hasFullscreen(group))
    }
}

/// A window preview: the ScreenCaptureKit thumbnail, or an app icon tile without it.
struct WindowPreview: View {
    let window: TrackedWindow
    @ObservedObject var thumbnail: Thumbnail
    @ObservedObject var prefs = Preferences.shared
    /// SO-110: private windows show only their icon while Meeting mode is on.
    @ObservedObject var meeting = MeetingMode.shared
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let picture = prefs.livePreviews && !meeting.hides(window) ? thumbnail.image : nil
        // The picture is an overlay so a tall or very wide window can't stretch the tile.
        LinearGradient(colors: [Color(hex: 0xfffdfb), Color(hex: 0xf5f1ec)], startPoint: .top, endPoint: .bottom)
        .overlay {
            if picture == nil, let icon = window.app?.icon {
                Image(nsImage: icon).resizable().frame(width: 40, height: 40)
            }
        }
        .overlay(alignment: .top) {
            if let picture { Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill) }
        }
        .overlay(alignment: .bottom) {
            if meeting.hides(window) {
                Text("Private").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.ink2).padding(.bottom, 4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(contrast == .increased ? Theme.ink2 : Theme.line))
        .shadow(color: Color(hex: 0x7a4a2a, alpha: 0.18), radius: 8, y: 4)
    }
}

/// Compact rail tile (SO-034): app icons and a number badge.
struct CompactTile: View {
    let group: StageGroup
    let number: Int
    @ObservedObject var controller: StageController
    @ObservedObject var model: StripModel
    @State private var hover = false
    /// SO-034: a preview popover after a short hover.
    @State private var preview = false
    @State private var hoverWork: DispatchWorkItem?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let icons = controller.appIcons(of: group)
        let pressed = model.pressed == group.id
        let scale: CGFloat = pressed && !reduceMotion ? 0.95 : 1
        VStack(spacing: 2) {
            HStack(spacing: -6) {
                ForEach(Array(icons.enumerated()), id: \.offset) { _, i in Image(nsImage: i).resizable().frame(width: 26, height: 26) }
            }
            if let key = Preferences.shared.groupKeyHint(number) { Text(key).font(Theme.mono).foregroundStyle(Theme.ink) }
        }
        .frame(width: 56, height: 56)
        .accessibilityHidden(true)
        .background(GlassBack(shape: RoundedRectangle(cornerRadius: 12), highlighted: hover || pressed))
        .scaleEffect(scale)
        .overlay {
            if model.renaming == group.id {
                RenameField(group: group, controller: controller, model: model).frame(width: 76).fixedSize()
            }
        }
        .overlay(alignment: .topTrailing) {
            if controller.hasFullscreen(group) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 15, height: 15)
                    .background(Circle().fill(Theme.spot))
                    .offset(x: 3, y: -3)
                    .help("Full screen")
            }
        }
        .overlay {
            if model.dropTarget == group.id {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.spot, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
            }
        }
        .onHover { h in
            hover = h
            hoverWork?.cancel()
            if h {
                let work = DispatchWorkItem { preview = true }
                hoverWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
            } else {
                preview = false
            }
        }
        .popover(isPresented: $preview, arrowEdge: popoverEdge) {
            CompactPreview(group: group, controller: controller)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            hoverWork?.cancel()
            preview = false
            // SO-025: ⌥-click adds the group to the stage, like Stage Manager's shift-click.
            StripManager.shared.open(group.id, add: NSEvent.modifierFlags.contains(.option))
        }
        .contextMenu {
            GroupMenu(group: group, controller: controller, rename: {
                hoverWork?.cancel()
                preview = false
                model.renaming = group.id
            })
        }
        .tileDragAndDrop(group, model: model, controller: controller)
        .help("\(group.name) · ⌥-click to add to the stage")
        .modifier(GroupAccess(group: group, label: controller.spokenLabel(group, number: number),
                              renaming: model.renaming == group.id, controller: controller, model: model))
    }
}

extension CompactTile {
    /// The popover opens toward the stage.
    var popoverEdge: Edge {
        switch model.edge {
        case .left: return .trailing
        case .right: return .leading
        case .top: return .bottom
        case .bottom: return .top
        }
    }
}

/// SO-034: what a compact tile shows on hover: the group's windows and name.
struct CompactPreview: View {
    let group: StageGroup
    @ObservedObject var controller: StageController

    var body: some View {
        let windows = controller.windows(of: group)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(Color(hexString: group.color)).frame(width: 8, height: 8)
                Text(group.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                Text(windows.count == 1 ? "1 window" : "\(windows.count) windows")
                    .font(.system(size: 11)).foregroundStyle(Theme.ink2)
            }
            if windows.isEmpty {
                Text("Empty").font(.caption).foregroundStyle(Theme.ink2)
            } else {
                HStack(spacing: 8) {
                    ForEach(windows.prefix(3), id: \.id) { w in
                        VStack(spacing: 4) {
                            WindowPreview(window: w, thumbnail: controller.thumbnails.thumbnail(for: w.id)).frame(width: 132, height: 84)
                            Text(w.title.isEmpty ? w.snapshot.appName : w.title)
                                .font(.system(size: 10.5)).foregroundStyle(Theme.ink2).lineLimit(1).frame(width: 132)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Color(hex: 0xfffdfb))
    }
}

/// SO-014: marks a group holding a native full screen window, which Stage One leaves alone.
struct FullscreenBadge: View {
    var body: some View {
        Text("Full screen")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Theme.spotSoft))
            .overlay(Capsule().strokeBorder(Theme.spot.opacity(0.35)))
            .offset(x: 4, y: 4)
    }
}

struct NumberBadge: View {
    let number: Int
    var body: some View {
        Text(Preferences.shared.groupKeyHint(number) ?? "\(number)")
            .font(Theme.mono.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Theme.spot))
            .offset(x: -4, y: -6)
    }
}

/// "+ New group" drop slot (SO-022).
struct NewGroupSlot: View {
    @ObservedObject var model: StripModel
    var body: some View {
        if !model.dragging {
            // SO-160: always in reach, so grouping doesn't depend on finding a menu.
            Button { Panels.shared.show(.groupApps) } label: {
                Text(model.size == .compact ? "+" : "+ Group apps")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ink)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(GlassBack(shape: Capsule()))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Put several apps in one group")
            .accessibilityLabel("Group apps")
        } else {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(model.dropOnNew ? Theme.spot : Theme.ink3, style: StrokeStyle(lineWidth: 2, dash: model.dropOnNew ? [] : [6, 4]))
                .frame(width: 150, height: 60)
                .overlay(Text("+ New group").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ink))
                .background(GlassBack(shape: RoundedRectangle(cornerRadius: 10)))
                .background(GeometryReader { geo in
                    Color.clear.preference(key: NewSlotFrameKey.self, value: geo.frame(in: .named("strip")))
                })
        }
    }
}

/// Right-click menu (SO-023).
struct GroupMenu: View {
    let group: StageGroup
    let controller: StageController
    let rename: () -> Void

    var body: some View {
        Button("Show on stage") { controller.switchTo(group.id) }
        Button("Add to stage  ⌥-click") { controller.addToStage(group.id) }
        Divider()
        Button("Choose apps…") { GroupAppsPanel.show(editing: group.id) }
        Menu("Combine with") {
            ForEach(controller.desk.groups.filter { $0.id != group.id }) { other in
                Button(other.id == controller.desk.activeID ? "\(other.name) (on stage)" : other.name) {
                    controller.combine(group.id, into: other.id)
                }
            }
        }
        Button("Rename…", action: rename)
        Menu("Colour") {
            ForEach(GroupColor.palette, id: \.self) { hex in
                Button { controller.setColor(group.id, hex) } label: {
                    Label(GroupColorNames.name(hex), systemImage: group.color == hex ? "checkmark.circle.fill" : "circle.fill")
                }
            }
        }
        if NSScreen.screens.count > 1 {
            Menu("Move to display") {
                ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { i, screen in
                    Button(screen.localizedName) { controller.moveGroup(group.id, toDisplay: Displays.stableID(of: screen)) }
                }
            }
        }
        Divider()
        Button("Close group") { controller.closeGroup(group.id) }
    }
}

/// Drag a group onto another to reorder the strip (SO-023).
struct ReorderDrop: DropDelegate {
    let target: UUID
    let model: StripModel
    let controller: StageController

    func validateDrop(info: DropInfo) -> Bool { model.reordering != nil }

    func dropEntered(info: DropInfo) {
        guard let moving = model.reordering, moving != target,
              let from = controller.desk.groups.firstIndex(where: { $0.id == moving }),
              let to = controller.desk.groups.firstIndex(where: { $0.id == target }) else { return }
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) {
            controller.reorder(from: from, to: to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        model.reordering = nil
        return true
    }
}

enum GroupColorNames {
    static func name(_ hex: String) -> String {
        ["#ef6f2e": "Stage orange", "#3b63e0": "Blue", "#f2b33d": "Amber", "#e0503d": "Red",
         "#8a5cd6": "Violet", "#d6457f": "Pink", "#2f8fd8": "Sky", "#b9bcc7": "Slate"][hex] ?? hex
    }
}

struct TileFrameKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

struct NewSlotFrameKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = nextValue() ?? value
    }
}

/// SO-024: filters the strip by group or app name. Esc clears it.
struct StripSearchField: View {
    @Binding var text: String
    /// Return opens the first match.
    let openFirst: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.ink2)
                .accessibilityHidden(true)
            TextField("Find a group", text: $text, prompt: Text("Find a group").foregroundStyle(Theme.ink2))
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.ink)
                .focused($focused)
                .onSubmit(openFirst)
                .onExitCommand {
                    text = ""
                    focused = false
                    StripManager.shared.releaseKeyboard()
                }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10)).foregroundStyle(Theme.ink2)
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(GlassBack(shape: Capsule(), fill: Color(hex: 0xfffcf9, alpha: 0.94)))
        .overlay(Capsule().strokeBorder(focused ? Theme.spot : Theme.line))
    }
}
