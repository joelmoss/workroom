import DesignSystem
import SwiftUI

/// The sidebar's Agents view's list of every coding agent (#754, #763), under its Overview row
/// (`SidebarAgentsView`): the prototype's variant D, compact. Each row is its status mark, task
/// title and time in state on one line, and what it is doing right now under it, grouped by status
/// under small headings, Ended folded. A click goes to its terminal. Laid out on the
/// sidebar's columns: the marks under the Overview glyph, the titles under its name, the times
/// under its shortcut. It reads `AgentsDirectory.shared` itself; the window says which session its
/// focused terminal shows (`\.agentsFocusedSession`), whose row wears the selection.
struct AgentsSidebarList: View {
  /// The window's past conversations, as its Agents tab last read them: which conversations run
  /// again, so a kept Ended row the tab leaves out is left out here too (#844). Only the tab
  /// reads them.
  let past: AgentsPastSessions
  @State private var list = AgentsList()
  @State private var follower: AgentsTabsFollower?
  @Environment(\.agentsFocusedSession) private var focusedSession
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    List {
      if list.rows.isEmpty {
        Text("No coding agents running")
          .font(.system(size: 12))
          .foregroundStyle(tokens.fgDim)
          .padding(.leading, AgentsSidebarMetrics.leading)
          .frame(height: SidebarRowMetrics.rowHeight)
          .listRowInsets(EdgeInsets())
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
          .help("Coding agents in any terminal, in any window or on any host, show here")
          .accessibilityIdentifier("sidebar.agents.empty")
      }
      ForEach(list.sections) { section in
        AgentsSidebarHeading(section: section) {
          withAnimation(rowAnimation) { list.toggleCollapsed(section.id) }
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        if !section.isCollapsed {
          ForEach(section.rows) { row in
            SidebarHoverRegion { hovered in
              AgentsSidebarRow(
                row: row, hovered: hovered,
                isRunningAgain: AgentsList.runningPlace(of: row, in: list.running) != nil
              )
              .equatable()
              .listRowInsets(EdgeInsets())
              .listRowSeparator(.hidden)
              .listRowBackground(
                SidebarOpenRowBackground(hovered: hovered, selected: row.id == focusedSession))
            }
            .id(row.id)
          }
        }
      }
    }
    .sidebarListStyle()
    .background(SidebarOverlayScrollers())
    .animation(rowAnimation, value: list.sections)
    .onHover { list.isPointerInside = $0 }
    .onChange(of: past.running, initial: true) { _, running in list.running = running }
    .onAppear {
      // Ended lists the sessions whose terminal ended too (#772), folded with its count; the
      // past conversations are the tab's alone.
      list.endedStore = .shared
      list.start()
      let follower = AgentsTabsFollower(list: list)
      follower.start()
      self.follower = follower
      AgentsTicker.shared.begin()
    }
    .onDisappear {
      list.isPointerInside = false
      list.stop()
      follower?.stop()
      follower = nil
      AgentsTicker.shared.end()
    }
  }

  private var rowAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.2) }
}

/// The sidebar's Agents rows' columns, on the Overview row's: its glyph column, its text, its
/// shortcut's trailing edge.
@MainActor
enum AgentsSidebarMetrics {
  /// The mark column's leading edge, inside the List's own inset: the Overview glyph's.
  static let leading = ProjectSidebar.rowInsets.leading
  /// The time's trailing edge: the Overview row's shortcut's.
  static let trailing = SidebarRowMetrics.iconColumnInset + Spacing.xs
  /// The mark column, and between it and the title: the Overview row's glyph and spacing.
  static let markColumn = SidebarRowMetrics.caretWidth
  static let markGap = Spacing.s
  /// The first line's height.
  static let firstLine: CGFloat = 16
}

/// A status group's small heading in the sidebar: its name in capitals and its count, folding the
/// group on a click.
struct AgentsSidebarHeading: View {
  let section: AgentsList.Section
  let toggle: () -> Void
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Button(action: toggle) {
      HStack(spacing: Spacing.s) {
        Text(section.title.uppercased())
          .font(.system(size: 11, weight: .semibold))
          .kerning(0.44)
          .foregroundStyle(tokens.fgMuted)
        Text("\(section.rows.count)")
          .font(.system(size: 11, weight: .medium).monospacedDigit())
          .foregroundStyle(tokens.fgDim)
        Spacer(minLength: Spacing.s)
        Image(systemName: "chevron.right")
          .font(.system(size: 8.5, weight: .bold))
          .foregroundStyle(tokens.fgDim)
          .rotationEffect(.degrees(section.isCollapsed ? 0 : 90))
          .opacity(hovered || section.isCollapsed ? 1 : 0)
          .frame(width: SidebarRowMetrics.iconColumnWidth)
      }
      .padding(.top, Spacing.m)
      .padding(.bottom, Spacing.xs)
      .padding(.leading, AgentsSidebarMetrics.leading)
      .padding(.trailing, SidebarRowMetrics.iconColumnInset)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(section.isCollapsed ? "Show \(section.title)" : "Hide \(section.title)")
    .accessibilityLabel("\(section.title), \(section.rows.count)")
    .accessibilityValue(section.isCollapsed ? "collapsed" : "expanded")
    .accessibilityAddTraits(.isHeader)
    .accessibilityIdentifier("sidebar.agents.section.\(section.id)")
  }
}

/// One coding agent in the sidebar: its mark, title and time on one line, what it is doing right
/// now under it. A waiting row's title is in the waiting colour. A click goes to its terminal.
struct AgentsSidebarRow: View, Equatable {
  let row: AgentRow
  let hovered: Bool
  /// An ended row's conversation runs again in another terminal (`AgentsList.runningPlace`), so
  /// the Agents tab offers no Resume for it.
  var isRunningAgain = false
  @Environment(\.themeTokens) private var tokens

  private typealias M = AgentsSidebarMetrics

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.row == rhs.row && lhs.hovered == rhs.hovered && lhs.isRunningAgain == rhs.isRunningAgain
  }

  var body: some View {
    HStack(alignment: .top, spacing: M.markGap) {
      AgentStatusMark(group: row.group, stale: row.isStale, size: 14)
        .frame(width: M.markColumn, height: M.firstLine)
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: Spacing.m) {
          Text(row.sidebarTitle)
            .font(.system(size: 12.5, weight: row.title.isWeak ? .regular : .medium))
            .foregroundStyle(titleColor)
            .lineLimit(1)
            .truncationMode(row.title.isWeak ? .middle : .tail)
          Spacer(minLength: 0)
          AgentTimeLabel(since: row.since, font: .system(size: 10.5))
        }
        .frame(height: M.firstLine)
        if let rightNow = row.rightNow {
          AgentRightNowLine(rightNow: rightNow, compact: true)
        }
        if let shells = row.backgroundShells {
          AgentBackgroundShellsLine(text: shells, compact: true)
        }
      }
    }
    .padding(.vertical, 5)
    .padding(.leading, M.leading)
    .padding(.trailing, M.trailing)
    .contentShape(Rectangle())
    .onTapGesture(perform: activate)
    .help(row.isRecordedEnded ? row.tooltip + "\n" + endedHint : row.tooltip)
    .accessibilityElement(children: .ignore)
    .agentRowAccessibility(row)
    .accessibilityAddTraits(.isButton)
    .accessibilityHint(row.isRecordedEnded ? endedHint : "Goes to its terminal")
    .accessibilityAction { activate() }
    .accessibilityIdentifier("sidebar.agents.row.\(row.id.uuidString)")
  }

  static let endedHint =
    "Its terminal has ended. Click to open the Agents tab, where you can resume it."
  /// An ended row's hint while its conversation runs again in another terminal (#844).
  static let runningAgainHint =
    "Its terminal has ended, and its conversation is running again in another terminal."

  private var endedHint: String { isRunningAgain ? Self.runningAgainHint : Self.endedHint }

  /// Goes to its terminal; for an ended session whose terminal has gone (#772), opens the
  /// Agents tab, where it can be resumed: a click here never starts a program.
  private func activate() {
    if row.isRecordedEnded {
      if let store = WindowRegistry.shared.keyStore {
        store.showAgentsTab()
      } else {
        NSSound.beep()
      }
      return
    }
    if !AgentsNavigator.shared.open(sessionID: row.id) { NSSound.beep() }
  }

  private var titleColor: Color {
    if row.group == .needsYou { return tokens.warning }
    return row.title.isWeak ? tokens.fgMuted : tokens.fg
  }
}

extension EnvironmentValues {
  /// The session the window's focused terminal shows, whose row in the sidebar's Agents list wears
  /// the selection; nil while the window shows none (the Agents tab, or no terminal).
  @Entry var agentsFocusedSession: UUID? = nil
}
