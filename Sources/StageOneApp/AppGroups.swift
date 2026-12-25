import AppKit
import SwiftUI
import StageOneCore
import WindowKit

/// SO-160: putting apps together. The desk rules are in `AppGrouping`; this makes the windows
/// follow, and offers Undo.
extension StageController {
    /// Bundle id of every open window, minimised ones and those on other Spaces included.
    var windowApps: [CGWindowID: String] { NewWindowService.shared.windowApps }
    var knownAppNames: [String: String] { NewWindowService.shared.appNames }

    /// Puts apps in one group with all their windows, or changes the apps of a group.
    /// A new group takes the stage.
    @discardableResult
    func setApps(_ chosen: [String], name: String? = nil, of existing: UUID? = nil) -> UUID? {
        guard isRunning else { return nil }
        let before = desk
        var made: UUID?
        mutateDesk { made = $0.setApps(chosen, name: name, of: existing, apps: windowApps, names: knownAppNames) }
        guard let made else { return nil }
        // A stage left without windows gives way too.
        if made != desk.activeID, existing == nil || desk.active?.windowIDs.isEmpty == true {
            switchTo(made)
        } else {
            settleGroups()
        }
        let title = desk.groups.first { $0.id == made }?.name ?? "Group"
        offerUndo(existing == nil ? "“\(title)” is ready" : "Updated “\(title)”",
                  detail: chosen.count > 1 ? "Its apps come back here when you reopen them." : nil, before: before)
        return made
    }

    func combine(_ groupID: UUID, into target: UUID) {
        guard isRunning, let from = desk.groups.first(where: { $0.id == groupID })?.name,
              let to = desk.groups.first(where: { $0.id == target })?.name else { return }
        let before = desk
        mutateDesk { $0.combine(groupID, into: target, apps: windowApps) }
        settleGroups()
        offerUndo("Combined \(from) with \(to)", before: before)
    }

    /// One group per app, leaving the groups the user put together alone.
    func tidy() {
        guard isRunning else { return }
        let before = desk
        let kept = desk.groups.filter(\.isKept).count
        mutateDesk { $0 = $0.tidied(apps: windowApps, names: knownAppNames) }
        settleGroups()
        offerUndo("Tidied into one group per app",
                  detail: kept == 0 ? nil : "Kept the \(kept == 1 ? "group" : "\(kept) groups") you put together.", before: before)
    }

    /// Windows follow the desk after groups changed under them.
    private func settleGroups() {
        enforceStage()
        LayoutService.arrangeActive()
        raiseActive()
    }

    private func offerUndo(_ text: String, detail: String? = nil, before: Desk) {
        Toast.shared.show(text, detail: detail, action: (title: "Undo", run: {
            let c = StageController.shared
            guard c.isRunning else { return }
            c.mutateDesk { $0 = $0.undone(to: before) }
            c.settleGroups()
        }), duration: 10)
    }

    /// A kept group whose apps have all quit: offer to open them again.
    func offerToOpenApps(of group: StageGroup) {
        guard group.isKept, group.windowIDs.isEmpty else { return }
        let apps = (group.apps ?? []).filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
        guard !apps.isEmpty else { return }
        Toast.shared.show("The apps in “\(group.name)” are closed", detail: apps.map { Self.appName($0) }.joined(separator: ", "),
                          action: (title: "Open", run: {
                              for app in apps {
                                  guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else { continue }
                                  NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                              }
                          }), duration: 10)
    }

    /// An app's name, also when it isn't open.
    static func appName(_ bundleID: String) -> String {
        if let name = shared.knownAppNames[bundleID] { return name }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return url.deletingPathExtension().lastPathComponent
    }

    static func appIcon(_ bundleID: String) -> NSImage? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    /// Open apps by name, bundle id or a fuzzy match, for the command line. Nil if one isn't open.
    func openApps(named queries: [String]) -> (found: [String], unknown: String?) {
        let open = Set(windowApps.values)
        let known = open.sorted().map { (id: $0, name: Self.appName($0)) }
        var found: [String] = []
        for q in queries {
            let exact = known.first { $0.name.caseInsensitiveCompare(q) == .orderedSame || $0.id == q }
            guard let app = exact ?? Fuzzy.rank(known, query: q, key: { $0.name }).first else { return (found, q) }
            if !found.contains(app.id) { found.append(app.id) }
        }
        return (found, nil)
    }
}

/// The "Group apps" panel: tick the apps that belong together.
@MainActor
enum GroupAppsPanel {
    private static var panel: GlassPanel?

    /// `group` nil makes a new group.
    static func show(editing group: UUID? = nil) {
        let c = StageController.shared
        guard c.isRunning else {
            Toast.shared.show("Stage One is paused", detail: "Resume it to group apps.")
            return
        }
        panel?.close()
        let rows = makeRows(editing: group)
        guard rows.count > 1 || group != nil else {
            Toast.shared.show("Open another app first", detail: "A group needs two apps or more.")
            return
        }
        let height = GroupAppsView.listHeight(rows.count) + 190
        let p = GlassPanel(size: CGSize(width: 380, height: height)) {
            GroupAppsView(group: group.flatMap { id in c.desk.groups.first { $0.id == id } }, rows: rows,
                          onDone: { GroupAppsPanel.panel?.close() })
        }
        panel = p
        p.present()
    }

    /// Apps on stage first, then in strip order.
    private static func makeRows(editing group: UUID?) -> [GroupAppsView.Row] {
        let c = StageController.shared
        let apps = c.windowApps
        let edited = c.desk.groups.first { $0.id == group }
        let first = edited ?? c.desk.active
        let groups = [first].compactMap { $0 } + c.desk.groups.filter { $0.id != first?.id }
        var order: [String] = [], windows: [String: Int] = [:], home: [String: String] = [:]
        for g in groups {
            for id in g.windowIDs {
                guard let app = apps[id] else { continue }
                if windows[app] == nil { order.append(app); home[app] = g.name }
                windows[app, default: 0] += 1
            }
        }
        // Apps this group remembers that aren't open now.
        for app in edited?.apps ?? [] where windows[app] == nil { order.append(app) }
        return order.map { app in
            let n = windows[app] ?? 0
            let detail = n == 0 ? "Not open" : "\(home[app] ?? "") · \(n) window\(n == 1 ? "" : "s")"
            return GroupAppsView.Row(id: app, name: StageController.appName(app), detail: detail, icon: StageController.appIcon(app))
        }
    }
}

struct GroupAppsView: View {
    struct Row: Identifiable {
        let id: String
        let name: String
        let detail: String
        let icon: NSImage?
    }

    let group: StageGroup?
    let rows: [Row]
    let onDone: () -> Void
    @State private var chosen: Set<String>
    @State private var name: String
    @FocusState private var focused: Bool

    static func listHeight(_ rows: Int) -> CGFloat { CGFloat(min(max(rows, 1), 8)) * 42 }

    init(group: StageGroup?, rows: [Row], onDone: @escaping () -> Void) {
        self.group = group
        self.rows = rows
        self.onDone = onDone
        let c = StageController.shared
        let apps = c.windowApps
        // A new group starts from what is on stage, unless that is a group made earlier.
        let stage = c.desk.active?.isKept == true ? nil : c.desk.active
        let start = group ?? stage
        let ticked = Set((start?.windowIDs ?? []).compactMap { apps[$0] }).union(group?.apps ?? [])
        _chosen = State(initialValue: ticked)
        _name = State(initialValue: group?.name ?? "")
    }

    private var picked: [String] { rows.map(\.id).filter { chosen.contains($0) } }
    private var ready: Bool { picked.count >= (group == nil ? 2 : 1) }
    private var suggestion: String {
        Desk.suggestedName(for: rows.filter { chosen.contains($0.id) }.map(\.name))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(group == nil ? "Group apps" : "Apps in this group").font(Theme.display(17)).foregroundStyle(Theme.ink)
            TextField("Group name", text: $name, prompt: Text(suggestion).foregroundStyle(Theme.ink3))
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.85)))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(focused ? Theme.spot : Theme.line, lineWidth: focused ? 1.5 : 1))
                .focused($focused)
            ScrollView {
                VStack(spacing: 2) { ForEach(rows) { row($0) } }
            }
            .frame(height: Self.listHeight(rows.count))
            HStack {
                Text("Opening one of these apps later brings this group back.")
                    .font(.system(size: 11)).foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", action: onDone).keyboardShortcut(.cancelAction)
                Button(group == nil ? "Group \(picked.count) apps" : "Save", action: save)
                    .buttonStyle(StageButtonStyle(kind: .spot))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
            }
        }
        .onAppear { focused = true }
    }

    private func row(_ row: Row) -> some View {
        let on = chosen.contains(row.id)
        return Button {
            if on { chosen.remove(row.id) } else { chosen.insert(row.id) }
        } label: {
            HStack(spacing: 10) {
                if let icon = row.icon { Image(nsImage: icon).resizable().frame(width: 26, height: 26) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink).lineLimit(1)
                    Text(row.detail).font(.system(size: 11)).foregroundStyle(Theme.ink2).lineLimit(1)
                }
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17)).foregroundStyle(on ? Theme.spot : Theme.ink3)
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 9).fill(on ? Theme.spotSoft.opacity(0.7) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(row.name), \(row.detail)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func save() {
        guard ready else { return }
        onDone()
        StageController.shared.setApps(picked, name: name, of: group?.id)
    }
}
