import Defaults
import DesignSystem
import SwiftUI

extension DashboardWindowPreferences: Defaults.Serializable {}

/// Share temporary choices between windows as well. Only the Codable subset survives a relaunch.
@MainActor @Observable
final class DashboardWindowStore {
  static let shared = DashboardWindowStore()
  var preferences = Defaults[.dashboardWindowPreferences] {
    didSet { Defaults[.dashboardWindowPreferences] = preferences }
  }
}

struct DashboardWindowSettings: View {
  let inventory: DashboardFooter
  @Binding var selection: DashboardFooter.Entry.InspectorID?
  @Environment(\.themeTokens) private var tokens
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @GestureState private var drag: Drag?
  @State private var frames: [UUID: CGRect] = [:]
  private let store = DashboardWindowStore.shared

  private struct Drag {
    let id: UUID
    let distance: CGFloat
  }

  var body: some View {
    let groups = store.preferences.settingsGroups(inventory)
    let entries = groups.flatMap(\.entries)
    let selected = selection ?? entries.first?.inspectorID
    Section("Window footer accounts") {
      if let selected {
        TimelineView(.periodic(from: .now, by: 60)) { context in
          HStack(alignment: .top, spacing: Spacing.l) {
            accounts(groups, selected: selected, now: context.date)
              .frame(width: 172)
            Divider()
            if let entry = entries.first(where: { $0.inspectorID == selected }),
              let group = groups.first(where: { $0.id == entry.id.provider })
            {
              inspector(entry, group: group, now: context.date)
                .id(selected)
            } else {
              Text("Usage has changed. Select an account to edit its settings.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .formStyle(.columns)
        }
        .onAppear { if selection == nil { selection = selected } }
      }
      HStack {
        Spacer()
        Button("Restore CodexBar Order") { store.preferences.restoreOrder() }
          .disabled(!store.preferences.hasCustomOrder)
      }
    }
  }

  private func accounts(
    _ groups: [DashboardFooter.Group], selected: DashboardFooter.Entry.InspectorID, now: Date
  ) -> some View {
    ScrollViewReader { scroll in
      ScrollView {
        VStack(spacing: Spacing.m) {
          ForEach(groups) { group in
            VStack(spacing: Spacing.xxs) {
              HStack(spacing: Spacing.xs) {
                if group.id == "codex" { CodingAgentUsageSegment.logo(.codex) }
                if group.id == "claude" { CodingAgentUsageSegment.logo(.claude) }
                Text(group.name).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 0)
                reorder(group, named: group.name, among: groups, token: \.snapshotID) {
                  store.preferences.orderProviders($0)
                }
              }
              .padding(.vertical, Spacing.xs)
              ForEach(group.entries) { entry in
                let label = store.preferences.label(for: entry)
                let title = label.isEmpty ? entry.label : label
                let active = selected == entry.inspectorID
                Button {
                  selection = entry.inspectorID
                } label: {
                  HStack(spacing: Spacing.s) {
                    Text(title).lineLimit(1)
                    Spacer(minLength: 0)
                    if !store.preferences.isVisible(entry) {
                      Image(systemName: "eye.slash").accessibilityLabel("Hidden")
                    } else if entry.failed {
                      WarningGlyph().accessibilityLabel("Unavailable")
                    } else if let window = entry.windows.first {
                      DashboardQuotaBar(
                        window: window, now: now, showUsed: inventory.showUsed,
                        width: 36, compact: true
                      )
                      .accessibilityLabel(window.valueText(at: now, showUsed: inventory.showUsed))
                    }
                  }
                  .padding(Spacing.s)
                  .background(
                    active ? tokens.accent.opacity(0.18) : .clear,
                    in: RoundedRectangle(cornerRadius: Radius.xs)
                  )
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("dashboard.account.\(group.name) \(entry.label)")
                .help("\(group.name) \(title)")
                .contextMenu { accountMoves(entry, in: group) }
                .accessibilityActions { accountMoves(entry, in: group) }
                .simultaneousGesture(
                  reorderGesture(entry.snapshotID, among: group.entries, token: \.snapshotID) {
                    store.preferences.orderAccounts($0)
                  }, including: group.entries.count > 1 ? .all : .subviews
                )
                .modifier(
                  lift(
                    entry.snapshotID, among: group.entries.map(\.snapshotID), spacing: Spacing.xxs)
                )
                .id(entry.inspectorID)
              }
            }
            .modifier(lift(group.snapshotID, among: groups.map(\.snapshotID), spacing: Spacing.m))
          }
        }
        .coordinateSpace(name: "dashboard.order")
        .padding(Spacing.xs)
      }
      .frame(height: 350)
      .onChange(of: selected, initial: true) { scroll.scrollTo(selected) }
    }
  }

  @ViewBuilder private func accountMoves(
    _ entry: DashboardFooter.Entry, in group: DashboardFooter.Group
  )
    -> some View
  {
    let entries = group.entries
    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
      if index > 0 {
        Button("Move Up") {
          store.preferences.orderAccounts(moved(entries, from: index, to: index - 1))
        }
      }
      if index + 1 < entries.count {
        Button("Move Down") {
          store.preferences.orderAccounts(moved(entries, from: index, to: index + 1))
        }
      }
    }
  }

  private func inspector(
    _ entry: DashboardFooter.Entry, group: DashboardFooter.Group, now: Date
  ) -> some View {
    let name = "\(group.name) \(entry.label)"
    return VStack(alignment: .leading, spacing: Spacing.l) {
      Text(name).font(.headline)
      if let window = entry.windows.first {
        VStack(alignment: .leading, spacing: Spacing.s) {
          Text("\(window.title) · \(window.valueText(at: now, showUsed: inventory.showUsed))")
          GeometryReader { proxy in
            DashboardQuotaBar(
              window: window, now: now, showUsed: inventory.showUsed,
              width: proxy.size.width, compact: false)
          }.frame(height: 10)
        }.opacity(entry.dimmed(at: now) ? 0.65 : 1)
      }
      if let warning = entry.warning(at: now) {
        WarningLabel(warning).fixedSize(horizontal: false, vertical: true)
      }
      Divider()
      if entry.preferenceKey == nil {
        Text("Changes to this account last until the next reading.")
          .font(.callout).foregroundStyle(.secondary)
      }
      Toggle(
        "Show in window footer",
        isOn: Binding(
          get: { store.preferences.isVisible(entry) },
          set: { store.preferences.setVisible($0, for: entry) })
      )
      .toggleStyle(.checkbox)
      .accessibilityLabel("Show \(name) in the window footer")
      VStack(alignment: .leading, spacing: Spacing.xs) {
        Text("Label")
        TextField(
          entry.label,
          text: Binding(
            get: { store.preferences.label(for: entry) },
            set: { store.preferences.setLabel($0, for: entry) })
        )
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("Label for \(name)")
        .accessibilityIdentifier("dashboard.windowLabel.\(name)")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, Spacing.m)
    .fixedSize(horizontal: false, vertical: true)
  }

  // Keep the original slots still for hit testing. Only the rendered rows move until release.
  private func destination(_ drag: Drag, among ids: [UUID]) -> Int? {
    guard let start = frames[drag.id], let from = ids.firstIndex(of: drag.id) else { return nil }
    var to = from
    for (index, id) in ids.enumerated() {
      guard let frame = frames[id] else { continue }
      if index > from, start.maxY + drag.distance > frame.midY { to = index }
      if index < from, start.minY + drag.distance < frame.midY { return index }
    }
    return to
  }

  private func reorderGesture<Row>(
    _ id: UUID, among rows: [Row], token: KeyPath<Row, UUID>, apply: @escaping ([Row]) -> Void
  ) -> some Gesture {
    DragGesture(minimumDistance: 4, coordinateSpace: .named("dashboard.order"))
      .updating($drag) { value, state, _ in
        state = Drag(id: id, distance: value.translation.height)
      }
      .onEnded { value in
        let ids = rows.map { $0[keyPath: token] }
        let final = Drag(id: id, distance: value.translation.height)
        guard let from = ids.firstIndex(of: id), let to = destination(final, among: ids),
          from != to
        else { return }
        apply(moved(rows, from: from, to: to))
      }
  }

  private func lift(_ id: UUID, among ids: [UUID], spacing: CGFloat) -> RowLift {
    var offset: CGFloat = 0
    if let drag, let from = ids.firstIndex(of: drag.id), let index = ids.firstIndex(of: id),
      let to = destination(drag, among: ids), let frame = frames[drag.id]
    {
      if index == from {
        offset = drag.distance
      } else if index > from && index <= to {
        offset = -frame.height - spacing
      } else if index < from && index >= to {
        offset = frame.height + spacing
      }
    }
    return RowLift(
      id: id, lifted: drag?.id == id, offset: offset, animate: drag != nil && !reduceMotion,
      measure: { frames[id] = $0 })
  }

  private struct RowLift: ViewModifier {
    let id: UUID
    let lifted: Bool
    let offset: CGFloat
    let animate: Bool
    let measure: (CGRect?) -> Void
    @Environment(\.themeTokens) private var tokens

    func body(content: Content) -> some View {
      let shape = RoundedRectangle(cornerRadius: Radius.xs)
      content
        .background(lifted ? tokens.panel : .clear, in: shape)
        .overlay(shape.strokeBorder(lifted ? tokens.accent : .clear))
        .shadow(color: .black.opacity(lifted ? 0.22 : 0), radius: 4, y: 2)
        .offset(y: offset)
        .animation(animate && !lifted ? .easeOut(duration: 0.14) : nil, value: offset)
        .zIndex(lifted ? 1 : 0)
        .background {
          Color.clear.onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named("dashboard.order"))
          } action: {
            measure($0)
          }
          .onDisappear { measure(nil) }
          .id(id)
        }
    }
  }

  @ViewBuilder private func reorder<Row: Identifiable>(
    _ row: Row, named name: String, among rows: [Row], token: KeyPath<Row, UUID>,
    apply: @escaping ([Row]) -> Void
  ) -> some View {
    if rows.count > 1, let index = rows.firstIndex(where: { $0.id == row.id }) {
      HStack(spacing: Spacing.xs) {
        Button("Move \(name) Up", systemImage: "chevron.up") {
          apply(moved(rows, from: index, to: index - 1))
        }
        .disabled(index == 0)
        Button("Move \(name) Down", systemImage: "chevron.down") {
          apply(moved(rows, from: index, to: index + 1))
        }
        .disabled(index == rows.count - 1)
        Image(systemName: "line.3.horizontal")
          .foregroundStyle(.secondary)
          .help("Drag to reorder \(name)")
          .gesture(reorderGesture(row[keyPath: token], among: rows, token: token, apply: apply))
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
  }

  private func moved<Row>(_ rows: [Row], from source: Int, to destination: Int) -> [Row] {
    var result = rows
    let item = result.remove(at: source)
    result.insert(item, at: destination)
    return result
  }
}
