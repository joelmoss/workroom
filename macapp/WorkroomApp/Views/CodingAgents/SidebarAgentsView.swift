import DesignSystem
import SwiftUI
import WorkroomDomain

/// The sidebar's Agents view (#754, ADR 0083's third switcher view): the Overview row, which opens
/// the Agents tab, over the list of every coding agent (`AgentsSidebarList`). Shown only while
/// Agents is on in Settings ▸ Labs.
struct SidebarAgentsView: View {
  let store: AppStore

  var body: some View {
    VStack(spacing: 0) {
      SidebarAgentsOverviewRow(store: store)
        .padding(.bottom, Spacing.xs)
      AgentsSidebarList(
        past: store.agentsPastSessions, keyboardRequested: store.agentsListWantsKeyboard,
        takeKeyboardRequest: { store.takeAgentsListKeyboardRequest() }
      )
      .environment(
        \.agentsFocusedSession, store.showsAgentsTab ? nil : store.focusedTerminalSession
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
  }
}

/// The Agents view's first row, Overview (⇧⌘A): it focuses the window's Agents tab wherever it is,
/// opening one standalone when there is none, and wears the selection while that tab is the
/// focused one. Laid out as the Open and Projects views' rows are, its glyph over the switcher's.
struct SidebarAgentsOverviewRow: View {
  let store: AppStore
  @State private var hovered = false

  var body: some View {
    let selected = store.showsAgentsTab
    let hint = Shortcuts.shared.table.label(for: .agentsTab)
    Button {
      store.showAgentsTab()
    } label: {
      HStack(spacing: Spacing.s) {
        Image(systemName: AgentsIcon.systemImage)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(selected ? Color.primary : Color.secondary)
          .frame(width: SidebarRowMetrics.caretWidth)
        Text("Overview")
          .lineLimit(1)
        Spacer(minLength: Spacing.s)
        if let hint {
          Text(hint)
            .font(.callout)
            .foregroundStyle(.tertiary)
            .padding(.trailing, SidebarRowMetrics.iconColumnInset + Spacing.xs)
        }
      }
      .frame(height: SidebarRowMetrics.rowHeight)
      .padding(.vertical, ProjectSidebar.rowInsets.top)
      .padding(.leading, SidebarRowMetrics.listContentInset + ProjectSidebar.rowInsets.leading)
      .padding(.trailing, SidebarRowMetrics.listContentInset)
      .contentShape(Rectangle())
      .background {
        if selected {
          SidebarSelectedRowFill()
        } else {
          RowHighlight(
            selected: false, hovered: hovered,
            horizontalPadding: SidebarRowMetrics.listContentInset)
        }
      }
    }
    .buttonStyle(.plain)
    .sidebarRowHover($hovered)
    .help("Every coding agent, in every window and on every host" + (hint.map { " (\($0))" } ?? ""))
    .accessibilityLabel("Overview")
    .accessibilityHint("Opens the Agents tab")
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier("sidebar.agents.overview")
  }
}
