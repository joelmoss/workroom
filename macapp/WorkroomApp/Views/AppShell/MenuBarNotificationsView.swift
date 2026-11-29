import SwiftUI

/// The menu bar item's popover (issue #33): requests waiting on the user, app-wide (#358), then the
/// shared `NotificationsList`. The `MenuBarController` only opens this when there is something to
/// list (an empty click focuses the app instead); the list's own "No notifications" state covers
/// the brief window where it drains while the popover is open. No header or Clear
/// button (clearing lives in the in-app inspector); tapping a row opens its terminal (which
/// activates the app) and then closes the popover via `onClose` — passed in by the controller,
/// since `@Environment(\.dismiss)` is inert in a hand-hosted `NSPopover`.
struct MenuBarNotificationsView: View {
  /// The app-level registry (issue #70). Its `notifications` is the one list every window shares
  /// (ADR 0064); a tap opens the terminal in whichever window holds it (`WindowRegistry.open`).
  @ObservedObject var registry: WindowRegistry
  @ObservedObject var alerts: ProgramStatusAlerts = .shared
  /// Closes the hosting popover (wired to `NSPopover.performClose` by `MenuBarController`).
  let onClose: () -> Void

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        if !alerts.waiting.isEmpty {
          WaitingSectionHeader(title: "Waiting for you")
          ForEach(alerts.waiting) { request in
            WaitingRow(request: request, place: alerts.place(of: request)) {
              alerts.open(request)
              onClose()
            }
          }
          // Every coding agent, waiting or not, in the Agents panel (#764): only with Agents on
          // in Settings ▸ Labs.
          if AgentsLab.shared.isOn {
            ShowAllAgentsRow {
              onClose()
              AgentsPanelController.shared.show()
            }
          }
          WaitingSectionHeader(title: "Unread notifications")
        }
        // App-wide, not a window's: it lists with no window or Quick Terminal open.
        NotificationsList(hidesRequests: true, onActivate: onClose)
          .environmentObject(ProjectStore.shared)
          .environmentObject(registry.notifications)
      }
    }
    .frame(width: 320, height: 360, alignment: .top)
  }
}

private struct WaitingSectionHeader: View {
  let title: String

  var body: some View {
    Text(title)
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 12)
      .padding(.top, 8)
      .padding(.bottom, 2)
      .accessibilityAddTraits(.isHeader)
  }
}

/// Show All Agents…, at the foot of "Waiting for you": opens the Agents panel.
private struct ShowAllAgentsRow: View {
  let onOpen: () -> Void
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let hint = Shortcuts.shared.table.hint(for: .agentsPanel)
    Button(action: onOpen) {
      HStack(spacing: 8) {
        Image(systemName: AgentsIcon.systemImage)
          .foregroundStyle(tokens.fgMuted)
          .frame(width: 16)
        Text("Show All Agents…").font(.callout)
        Spacer(minLength: 0)
        if let label = Shortcuts.shared.table.label(for: .agentsPanel) {
          Text(label).font(.callout).foregroundStyle(.tertiary)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(hovered ? tokens.hover : .clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help("See every coding agent in the Agents panel, waiting or not\(hint)")
    .accessibilityLabel("Show All Agents")
    .accessibilityIdentifier("menuBar.showAllAgents")
  }
}

/// One request a program waits on the user for: the terminal, its workroom, what it waits for.
private struct WaitingRow: View {
  let request: WaitingRequest
  let place: String?
  let onOpen: () -> Void
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let kind = ProgramStatusPresentation.sentence(request.record.kind)
    let title = place ?? "Terminal"
    Button(action: onOpen) {
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: "hand.raised.fill").foregroundStyle(tokens.warning)
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.callout).lineLimit(1)
          Text(kind).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          if request.stale {
            Text("Connection lost: status may be out of date")
              .font(.caption2).foregroundStyle(.tertiary)
          }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Go to \(title): \(kind)")
    .accessibilityLabel(
      "\(title), \(kind)\(request.stale ? ", may be out of date" : "")")
  }
}
