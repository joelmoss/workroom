import DesignSystem
import SwiftUI

/// The sidebar's Agents view's list of every coding agent (#754, #763), under its Overview row
/// (`SidebarAgentsView`): the prototype's variant D, compact. Each row is its status mark, task
/// title and time in state on one line, and what it is doing right now under it, grouped by status
/// under small headings, Ended folded. A click goes to its terminal. Laid out on the
/// sidebar's columns: the marks under the Overview glyph, the titles under its name, the times
/// under its shortcut. It reads `AgentsDirectory.shared` itself; the window says which session its
/// focused terminal shows (`\.agentsFocusedSession`), whose row wears the selection.
///
/// A row's agent card (#922, #925) opens beside it as the pointer rests on it, or as ↑ and ↓
/// choose it while the list has the keyboard: `AgentCardPresenter` decides when, from the events
/// this view hands it, and `AgentCardWindow` shows it. While the list has the keyboard its chosen
/// row wears the selection instead, ↩ goes to its terminal and Space grows its card into the peek.
struct AgentsSidebarList: View {
  /// The window's past conversations, as its Agents tab last read them: which conversations run
  /// again, so a kept Ended row the tab leaves out is left out here too (#844). Only the tab
  /// reads them.
  let past: AgentsPastSessions
  /// View ▸ Sidebar ▸ Agents (⌃⌘A) asked the list to take the keyboard
  /// (`AppStore.agentsListWantsKeyboard`), the keyboard's way into it.
  var keyboardRequested = false
  /// Takes that request, once: true while it stands.
  var takeKeyboardRequest: () -> Bool = { false }
  @State private var list = AgentsList()
  @State private var follower: AgentsTabsFollower?
  @State private var presenter = AgentCardPresenter()
  @State private var cardWindow: AgentCardWindow?
  /// The row ↑ and ↓ chose, which wears the selection while the list has the keyboard.
  @State private var chosen: UUID?
  @State private var pointerOverList = false
  @State private var pointerOverCard = false
  @FocusState private var listFocused: Bool
  @Environment(\.agentsFocusedSession) private var focusedSession
  @Environment(\.edgeRevealCardHover) private var edgeRevealCardHover
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    ScrollViewReader { proxy in
      rowsList
        .focusable()
        .focused($listFocused)
        // The chosen row's selection shows where the keys are.
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { press in
          handle(press, proxy: proxy) ? .handled : .ignored
        }
    }
    .onScrollPhaseChange { _, phase in
      // Only a scroll the user makes: ↑ and ↓ bringing a row into view animate it, and a row
      // inserted above moves the list with no phase at all.
      if phase == .interacting { presenter.scrolled() }
    }
    // The sections, not only the rows: a fold hides rows the card or the choice may be on.
    .onChange(of: list.sections, initial: true) { _, sections in
      presenter.sectionsChanged(sections)
      chosen = AgentsKeyboard.repaired(chosen, in: AgentsKeyboard.shownRows(sections))
    }
    .onChange(of: keyboardRequested, initial: true) { _, requested in
      guard requested, takeKeyboardRequest() else { return }
      // After this update: a list shown by the same request is only now in the window.
      DispatchQueue.main.async { listFocused = true }
    }
    .onChange(of: presenter.openRow) { cardWindow?.update() }
    .onChange(of: presenter.isPeek) { cardWindow?.update() }
    .onChange(of: listFocused) { _, focused in
      cardWindow?.listHasFocus = focused
      guard !focused else { return }
      chosen = nil
      // The keyboard went elsewhere (a click on a terminal): a card it opened goes with it,
      // one the pointer holds stays.
      if !pointerOverList, !pointerOverCard { presenter.selectedByKeyboard(nil) }
    }
  }

  private var rowsList: some View {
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
                isRunningAgain: AgentsList.runningPlace(of: row, in: list.running) != nil,
                onClick: { presenter.clicked() }
              )
              .equatable()
              .modifier(AgentCardRowActions(row: row, capturer: presenter.preview.capturer))
              .background(AgentCardAnchor(window: cardWindow, row: row.id))
              .modifier(AgentCardHoverReporter(id: row.id, hovered: hovered, presenter: presenter))
              .listRowInsets(EdgeInsets())
              .listRowSeparator(.hidden)
              .listRowBackground(
                SidebarOpenRowBackground(hovered: hovered, selected: isSelected(row.id)))
            }
            .id(row.id)
          }
        }
      }
    }
    .sidebarListStyle()
    .background(SidebarOverlayScrollers())
    .background(AgentCardAnchor(window: cardWindow))
    .animation(rowAnimation, value: list.sections)
    .onHover { inside in
      pointerOverList = inside
      holdOrder()
    }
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
      let window = AgentCardWindow(presenter: presenter, list: list)
      let holdReveal = edgeRevealCardHover
      window.onPointerInCard = { inside in
        pointerOverCard = inside
        holdOrder()
        // An unpinned sidebar stays out while the pointer reads its card.
        holdReveal?.callAsFunction(inside)
      }
      cardWindow = window
    }
    .onDisappear {
      pointerOverList = false
      pointerOverCard = false
      list.isPointerInside = false
      presenter.stop()
      cardWindow?.tearDown()
      cardWindow = nil
      list.stop()
      follower?.stop()
      follower = nil
      AgentsTicker.shared.end()
    }
  }

  private var rowAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.2) }

  /// The rows hold their order while the pointer is over the list or the card beside it, so a
  /// row never moves out from under the pointer as it crosses into the card.
  private func holdOrder() {
    list.isPointerInside = pointerOverList || pointerOverCard
  }

  /// A row wears the selection: the row ↑ and ↓ chose while the list has the keyboard, else the
  /// focused terminal's.
  private func isSelected(_ id: UUID) -> Bool {
    listFocused ? id == chosen : id == focusedSession
  }

  // MARK: Keys

  /// ↑ and ↓ choose a row and open its card after the show delay, ↩ goes to the chosen row's
  /// terminal, Space grows the open card into the peek. Esc reaches the card through the app's
  /// key monitor (`AgentCardWindow.escape`), and ⌥ too.
  private func handle(_ press: KeyPress, proxy: ScrollViewProxy) -> Bool {
    guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return false }
    let shown = AgentsKeyboard.shownRows(list.sections)
    switch press.key {
    case .upArrow, .downArrow:
      let action = AgentsKeyboard.action(
        for: press.key == .upArrow ? .up : .down, rows: shown, selected: chosen, filter: "",
        inFilter: false)
      guard case .select(let id) = action else { return action != .pass }
      chosen = id
      presenter.selectedByKeyboard(id)
      if let id {
        // The card opened mid-scroll (or waiting for its row to come on screen) takes the
        // row's settled place once the scroll ends.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
          proxy.scrollTo(id)
        } completion: {
          cardWindow?.scrollSettled()
        }
      }
      return true
    case .return:
      guard let id = chosen, let row = shown.first(where: { $0.id == id }) else { return false }
      presenter.clicked()
      AgentsSidebarRow.activate(row)
      return true
    case .space:
      return presenter.space(listHasFocus: true)
    default:
      return false
    }
  }
}

/// Hands the presenter a row's hover: the pointer came onto it or left it. Entered with ⌥ already
/// down, the presenter learns it now, since its key-down went by before.
private struct AgentCardHoverReporter: ViewModifier {
  let id: UUID
  let hovered: Bool
  let presenter: AgentCardPresenter

  func body(content: Content) -> some View {
    content.onChange(of: hovered) { _, hovered in
      if hovered {
        presenter.pointerEnteredRow(id)
        let flags = NSEvent.modifierFlags.intersection([.command, .shift, .option, .control])
        presenter.optionChanged(held: flags == .option)
      } else {
        presenter.pointerLeftRow(id)
      }
    }
  }
}

/// A row's accessibility actions (#922 stories 56–57): the card's answers, Open PR, and Read
/// Screen, which speaks the last lines of its screen. A leaf of its own, so a status sweep (which
/// Open PR reads) re-runs it and not the row.
private struct AgentCardRowActions: ViewModifier {
  let row: AgentRow
  let capturer: any AgentScreenCapturing
  var status: VCSStatusService = .shared

  private var pullRequest: AgentChanges.PullRequest? {
    guard let session = AgentsDirectory.shared.session(row.id),
      let workroom = AgentChanges.workroomRow(of: session)
    else { return nil }
    return AgentChanges(status.workroomStatuses[workroom]).pullRequest
  }

  func body(content: Content) -> some View {
    let pullRequest = pullRequest
    content
      .accessibilityActions {
        ForEach(row.answers) { answer in
          Button(answer.label) {
            guard let session = AgentsDirectory.shared.session(row.id) else { return }
            AgentAnswerers.shared.answer(answer, for: session)
          }
        }
        if let pullRequest, let url = URL(string: pullRequest.url), !pullRequest.url.isEmpty {
          Button("Open PR") { NSWorkspace.shared.open(url) }
        }
        Button("Read Screen") { readScreen() }
      }
  }

  private func readScreen() {
    let program = row.program.name
    guard let session = AgentsDirectory.shared.session(row.id) else {
      return announce(AgentCardScreen.spoken(.ended, program: program))
    }
    guard !session.rollup.stale else {
      return announce(AgentCardScreen.spoken(.stale, program: program))
    }
    Task { @MainActor in
      let text = await capturer.capture(session)
      announce(AgentCardScreen.spoken(.read(text), program: program))
    }
  }

  private func announce(_ text: String) {
    AccessibilityNotification.Announcement(text).post()
  }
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
  /// Told of a click before it goes to the terminal: the agent card closes.
  var onClick: () -> Void = {}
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
    // No `.help`: the agent card (#922) shows all the tooltip did, and more.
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
    onClick()
    Self.activate(row)
  }

  /// What a click on `row`, or on its agent card's body, does.
  static func activate(_ row: AgentRow) {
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
