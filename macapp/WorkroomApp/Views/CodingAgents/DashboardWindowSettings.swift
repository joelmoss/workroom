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
  private let store = DashboardWindowStore.shared

  var body: some View {
    let groups = store.preferences.settingsGroups(inventory)
    Section {
      ForEach(groups) { group in
        HStack {
          Text(group.name).fontWeight(.semibold)
          Spacer()
          reorder(group, named: group.name, among: groups, token: \.snapshotID) {
            store.preferences.orderProviders($0)
          }
        }
        ForEach(group.entries) { entry in
          let name = "\(group.name) \(entry.label)"
          HStack {
            Toggle(
              entry.label,
              isOn: Binding(
                get: { store.preferences.isVisible(entry) },
                set: { store.preferences.setVisible($0, for: entry) }
              )
            )
            .toggleStyle(.checkbox)
            .accessibilityLabel("Show \(name) in the window footer")
            TextField(
              "Window label",
              text: Binding(
                get: { store.preferences.label(for: entry) },
                set: { store.preferences.setLabel($0, for: entry) }
              )
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Window label for \(name)")
            .accessibilityIdentifier("dashboard.windowLabel.\(name)")
            if entry.preferenceKey == nil {
              Text("Temporary").font(.caption).foregroundStyle(.secondary)
            }
            reorder(entry, named: name, among: group.entries, token: \.snapshotID) {
              store.preferences.orderAccounts($0)
            }
          }
        }
      }
      Button("Restore CodexBar Order") { store.preferences.restoreOrder() }
        .disabled(!store.preferences.hasCustomOrder)
    } header: {
      Text("Window footer accounts")
    } footer: {
      Text(
        "These choices affect only the window footer. Clear a label to use the original name. "
          + "Temporary choices last until the next reading because CodexBar can reuse an account slot."
      )
    }
  }

  /// Drag only a random snapshot token. Never offer account IDs or labels to other apps.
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
          .draggable(row[keyPath: token].uuidString)
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.bordered)
      .controlSize(.small)
      .dropDestination(for: String.self) { items, _ in
        guard let source = rows.firstIndex(where: { $0[keyPath: token].uuidString == items.first }),
          source != index
        else { return false }
        apply(moved(rows, from: source, to: index))
        return true
      }
    }
  }

  private func moved<Row>(_ rows: [Row], from source: Int, to destination: Int) -> [Row] {
    var result = rows
    let item = result.remove(at: source)
    result.insert(item, at: destination)
    return result
  }
}
