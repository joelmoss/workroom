import AppKit
import DesignSystem
import SwiftUI
import WorkroomDomain

/// The Agents tab (#754, #761): a pane listing every coding agent (`TabContent.agents`). A sticky
/// header (the title, the status counts, By status / By project and the filter) over the groups of
/// rows. It reads `AgentsDirectory.shared` itself; what the tab keeps of itself (its grouping,
/// collapsed groups, scroll position and past conversations) is its `state`, which goes wherever
/// the tab goes, so coming back to it lands where it was.
///
/// Keys (`AgentsKeyboard`): ↑↓ select, ↩ opens the selected row's terminal, 1–3 answer it, and
/// typing filters. The rows hold still while the pointer is over them (`AgentsList`). It takes the
/// keys only while its pane is the focused one, so a terminal beside it in a split keeps them.
struct AgentsTabView: View {
  let state: AgentsTabState
  /// Its pane is the focused one.
  let isFocused: Bool
  @State private var list = AgentsList()
  @State private var follower: AgentsTabsFollower?
  /// Set once the rows are in, so the scroll view's first layout already has the row its saved
  /// position names.
  @State private var started = false
  @State private var selected: UUID?
  /// The row whose reply field has the keys: the tab's keys (1–3, ↩, typing to filter) stand
  /// aside, so a digit typed in a reply never answers the selected row.
  @State private var replying: UUID?
  /// The row whose reply field is open (Tab, or its Reply button): one at a time, so the rows stay
  /// compact. It stays open until Escape, its button, or another row's reply.
  @State private var replyOpen: UUID?
  @FocusState private var focus: AgentsTabFocus?
  /// The past conversations Ended lists under its ended sessions, and Running elsewhere (#772):
  /// the tab's, which outlive its view.
  private var past: AgentsPastSessions { state.past }
  private var layout: AgentsTabLayout { state.layout }
  /// Where the list is scrolled to: the id of the coding agent at its top, from the tab's `state`
  /// and written back to it. Its own `@State`, so `.scrollPosition` gets the same binding on every
  /// render: a fresh one each render (the pointer entering the list re-renders it) snapped the list
  /// back to that row's top, moving a heading out from under a click (#754).
  @State private var scrollID: AgentSession.ID?

  init(state: AgentsTabState, isFocused: Bool = true) {
    self.state = state
    self.isFocused = isFocused
    _scrollID = State(initialValue: state.scrollAnchor)
  }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(spacing: 0) {
      AgentsTabHeader(
        counts: list.counts, grouping: groupingBinding, filter: filterBinding, focus: $focus,
        onKey: handle)
      // The empty state carries the offer itself, centred with its message.
      if started, !isEmpty {
        AgentsHookOffer(
          inset: EdgeInsets(
            top: 0, leading: AgentsTabMetrics.headerInset, bottom: 12,
            trailing: AgentsTabMetrics.headerInset))
      }
      Hairline()
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    // Zero minimums, said outright: left unset, the frame passes up the tab's own minimum, which
    // its wrapped text (the hook offer, the empty state) makes tall when measured narrow, and the
    // pane outgrew its slot, clipping the tab's header and its last groups (#754).
    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    .background(ThemeFill.panel, ignoresSafeAreaEdges: [])
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("agents.tab")
    .onAppear(perform: appear)
    .onDisappear(perform: disappear)
    // While the tab is shown, its past conversations are read again quietly now and then, so a
    // conversation that ends in another terminal moves from Running elsewhere to Ended on its own.
    .task { await past.refreshWhileShown() }
    .onChange(of: AgentsKeyboard.shownRows(list.sections).map(\.id)) { _, ids in
      let repaired = AgentsKeyboard.repaired(selected, in: AgentsKeyboard.shownRows(list.sections))
      if repaired != selected { selected = repaired }
      if let open = replyOpen, !ids.contains(open) { replyOpen = nil }
      repairReplying(shown: ids)
    }
    .onChange(of: focus) { repairReplying() }
    // Its pane became the focused one (a click on its chip, ⌘1–9, a move): the list takes the
    // keys. Leaving it, they go with the pane that took focus.
    .onChange(of: isFocused) { _, focused in
      if focused { takeKeys() } else { focus = nil }
    }
    // ⌘F in the tab's pane: its filter.
    .onChange(of: state.findRequests) { focus = .filter }
    .onChange(of: endedCollapsed) { _, collapsed in if !collapsed { past.loadIfNeeded() } }
    .onChange(of: runningElsewhereCollapsed) { _, collapsed in
      if !collapsed { past.loadIfNeeded() }
    }
    .onChange(of: past.running, initial: true) { _, running in list.running = running }
  }

  // MARK: Ended and past conversations (#772)

  /// The past conversations to draw: matching the filter, none a row already shows, with one
  /// running in a Workroom terminal until that terminal's own row lists it (#871). Both
  /// groupings list them, in Ended and Running elsewhere after the other groups (2026-11-28).
  private var pastRows: [AgentPastRow] {
    past.visible(
      filter: list.filter, excluding: list.conversationKeys, agents: list.agentSessionIDs)
  }

  /// The conversations running in a terminal outside Workroom to draw, as `pastRows` are.
  private var runningRows: [AgentPastRow] {
    past.visibleRunningElsewhere(filter: list.filter, excluding: list.conversationKeys)
  }

  /// When the past conversations were last read: a Resume whose wait lapsed after it is still
  /// taken as under way (`AgentResumesInFlight.awaitsRead`), never read as long ago as can be.
  private var readAt: Date { past.loadedAt ?? .distantPast }

  private var endedCollapsed: Bool {
    list.collapsed.contains(AgentsList.sectionID(.ended))
  }

  private var runningElsewhereCollapsed: Bool {
    list.collapsed.contains(AgentsList.runningElsewhereID)
  }

  /// Nothing to list at all: no coding agent, and no past conversation either. While the first
  /// read is under way, or a host is still looking, it isn't known there are none, so the list
  /// stays, with the Ended heading (whose footer says it is looking, once open).
  private var isEmpty: Bool {
    list.rows.isEmpty && past.rows.isEmpty && past.phase == .loaded && !past.looking
  }

  /// The list's sections, with Ended always there, after the status or project groups: it lists
  /// the past conversations, whether or not a session ended. Running elsewhere follows it, last,
  /// while it lists any (`runningCount`).
  private func sections(runningCount: Int) -> [AgentsList.Section] {
    var sections = list.sections
    if !sections.contains(where: { $0.status == .ended }) {
      let id = AgentsList.sectionID(.ended)
      sections.append(
        AgentsList.Section(
          id: id, title: AgentStatusGroup.ended.title, status: .ended, rows: [],
          isCollapsed: list.collapsed.contains(id)))
    }
    if runningCount > 0 {
      let id = AgentsList.runningElsewhereID
      sections.append(
        AgentsList.Section(
          id: id, title: "Running elsewhere", status: nil, rows: [],
          isCollapsed: list.collapsed.contains(id)))
    }
    return sections
  }

  @ViewBuilder private var content: some View {
    if !started {
      Color.clear
    } else if isEmpty {
      AgentsTabEmptyState()
    } else if list.sections.isEmpty, pastRows.isEmpty, runningRows.isEmpty, !list.filter.isEmpty {
      AgentsTabNoMatches(filter: list.filter) {
        list.filter = ""
        focus = .filter
      }
    } else {
      rowsList
    }
  }

  private var rowsList: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          let pastRows = pastRows
          let runningRows = runningRows
          let sections = sections(runningCount: runningRows.count)
          ForEach(sections) { section in
            let isEnded = section.status == .ended
            let isRunning = section.id == AgentsList.runningElsewhereID
            AgentsTabSectionHeading(
              section: section, isFirst: section.id == sections.first?.id,
              count: section.rows.count
                + (isEnded ? pastRows.count : isRunning ? runningRows.count : 0),
              help: isRunning
                ? "Claude Code and Codex conversations running outside Workroom's terminals"
                : nil,
              toggle: { toggle(section) },
              clearAll: { isEnded ? list.clearEnded() : list.clearFinished() })
            if !section.isCollapsed {
              ForEach(section.rows) { row in
                rowView(row)
                  .padding(.horizontal, AgentsTabMetrics.groupInset)
                  .id(row.id)
              }
              if isEnded {
                ForEach(pastRows) { row in
                  pastRowView(row)
                    .padding(.horizontal, AgentsTabMetrics.groupInset)
                }
                AgentsPastFooter(past: past, shownCount: pastRows.count, filter: list.filter)
                  .padding(.horizontal, AgentsTabMetrics.groupInset)
              }
              if isRunning {
                ForEach(runningRows) { row in
                  pastRowView(row)
                    .padding(.horizontal, AgentsTabMetrics.groupInset)
                }
              }
            }
          }
        }
        .scrollTargetLayout()
        .padding(.bottom, AgentsTabMetrics.listBottomInset)
        .animation(rowAnimation, value: list.sections)
      }
      .scrollPosition(id: $scrollID, anchor: .top)
      .onChange(of: scrollID) { _, id in state.scrollAnchor = id }
      .onHover { list.isPointerInside = $0 }
      .focusable()
      .focused($focus, equals: .list)
      .focusEffectDisabled()
      .onKeyPress(phases: .down) { press in
        guard let key = AgentsTabKeys.key(press) else { return .ignored }
        return handle(key, proxy: proxy) ? .handled : .ignored
      }
    }
  }

  private func rowView(_ row: AgentRow) -> some View {
    let session = AgentsDirectory.shared.session(row.id)
    // An ended row resumes with what the host's daemon read of its conversation when it lists it
    // too: the profile it ran in, which hooks don't report, and the cwd its transcript recorded.
    var row = row
    if let conversation = row.ended?.conversation {
      row.ended?.conversation = past.resolved(conversation)
    }
    // One whose conversation runs again in another terminal never resumes: that would run it
    // twice.
    let running = AgentsList.runningPlace(of: row, in: past.running)
    let resumeOffer = row.ended.map {
      AgentsNavigator.shared.resumeOffer($0.conversation, workroom: $0.workroom, readAt: readAt)
    }
    return AgentsTabRow(
      row: row, workroomRow: session.flatMap(AgentChanges.workroomRow(of:)),
      isSelected: selected == row.id, listHasFocus: listHasKeys,
      isReplyOpen: replyOpen == row.id,
      canOpenInNewWindow: session.map(AgentsNavigator.shared.canOpenInNewWindow) ?? false,
      resumeOffer: resumeOffer ?? .unavailable(.noCommand),
      running: running, now: row.ended == nil ? nil : endedNow,
      actions: actions(for: row)
    )
    .equatable()
  }

  /// The time the Ended and Running elsewhere rows word when they were last active as of: now, to
  /// the minute, so they are drawn again at most once a minute as the tab is, and with each read
  /// of the past conversations (every 30 s while shown), which this reads to follow. Never a tick.
  private var endedNow: Date {
    _ = past.loadedAt
    let now = Date().timeIntervalSince1970
    return Date(timeIntervalSince1970: (now / 60).rounded(.down) * 60)
  }

  /// A past row: Ended's with Resume, off while its conversation runs in a Workroom terminal;
  /// Running elsewhere's with none, since resuming one would run it twice.
  private func pastRowView(_ row: AgentPastRow) -> some View {
    let workroom = row.match?.workroomKey
    let resumable = row.offersResume
    return AgentsPastRowView(
      row: row,
      offer: AgentsNavigator.shared.resumeOffer(
        row.conversation, workroom: workroom, readAt: readAt),
      now: endedNow,
      resume: {
        guard resumable else { return }
        if !AgentsNavigator.shared.resume(row.conversation, workroom: workroom, readAt: readAt) {
          NSSound.beep()
        }
      }
    )
    .equatable()
  }

  private func actions(for row: AgentRow) -> AgentsRowActions {
    let id = row.id
    let ended = row.ended
    return AgentsRowActions(
      open: { open(id) },
      answer: { answer in send(answer, to: id) },
      openInNewWindow: {
        if let session = AgentsDirectory.shared.session(id) {
          AgentsNavigator.shared.open(inNewWindow: session)
        }
      },
      clearStatus: {
        if let session = AgentsDirectory.shared.session(id) {
          AgentsNavigator.shared.clearStatus(of: session)
        }
      },
      showWorkroom: {
        if let session = AgentsDirectory.shared.session(id) {
          AgentsNavigator.shared.showWorkroom(of: session)
        }
      },
      replyFocus: { focused in
        if focused {
          replying = id
          selected = id
        } else if replying == id {
          replying = nil
        }
      },
      replyEscape: {
        replying = nil
        closeReply(id)
        focusList()
      },
      toggleReply: {
        guard replyOpen == id else { return openReply(id, proxy: nil) }
        let wasReplying = replying == id
        closeReply(id)
        if wasReplying { focusList() }
      },
      resume: {
        guard let ended, AgentsList.runningPlace(of: row, in: past.running) == nil,
          AgentsNavigator.shared.resume(
            ended.conversation, workroom: ended.workroom, readAt: readAt)
        else { return NSSound.beep() }
      },
      clear: { list.clearEnded(row) })
  }

  /// How the rows move as they re-sort or a group folds: none with Reduce Motion.
  private var rowAnimation: Animation? {
    reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.9)
  }

  // MARK: Following

  private func appear() {
    list.grouping = layout.grouping()
    if let collapsed = layout.collapsed() { list.restoreCollapsed(collapsed) }
    list.endedStore = .shared
    list.start()
    let follower = AgentsTabsFollower(list: list)
    follower.start()
    self.follower = follower
    AgentsTicker.shared.begin()
    past.loadIfNeeded()
    // Shown again: a conversation that ended in another terminal since the last read moves from
    // Running elsewhere to Ended.
    past.refreshIfStale()
    started = true
    takeKeys()
  }

  /// The list takes the keys once it is on screen and its pane is the focused one; a turn later,
  /// when it can.
  private func takeKeys() {
    guard isFocused else { return }
    DispatchQueue.main.async { if isFocused, focus == nil { focus = .list } }
  }

  private func disappear() {
    layout.setGrouping(list.grouping)
    layout.setCollapsed(list.collapsed)
    list.isPointerInside = false
    list.stop()
    follower?.stop()
    follower = nil
    AgentsTicker.shared.end()
    started = false
  }

  private var groupingBinding: Binding<AgentsList.Grouping> {
    Binding(
      get: { list.grouping },
      set: { grouping in
        withAnimation(rowAnimation) { list.grouping = grouping }
        layout.setGrouping(grouping)
      })
  }

  private var filterBinding: Binding<String> {
    Binding(get: { list.filter }, set: { list.filter = $0 })
  }

  private func toggle(_ section: AgentsList.Section) {
    withAnimation(rowAnimation) { list.toggleCollapsed(section.id) }
    layout.setCollapsed(list.collapsed)
  }

  // MARK: Actions

  private func open(_ id: UUID) {
    selected = id
    // An ended session the app keeps has no terminal to go to: a click selects it, and Resume
    // is its own button, so a click never starts a program.
    if list.rows.first(where: { $0.id == id })?.isRecordedEnded == true { return }
    if !AgentsNavigator.shared.open(sessionID: id) { NSSound.beep() }
  }

  /// ↩ on the selected row: its terminal, as a click goes there; for an ended session the app
  /// keeps, which has no terminal, its Resume, which selection shows in its time column. A beep
  /// when Resume is off (its tooltip says why).
  private func returnKey(_ id: UUID) {
    guard let row = list.rows.first(where: { $0.id == id }), row.isRecordedEnded,
      let ended = row.ended
    else { return open(id) }
    selected = id
    guard AgentsList.runningPlace(of: row, in: past.running) == nil,
      AgentsNavigator.shared.resume(
        past.resolved(ended.conversation), workroom: ended.workroom, readAt: readAt)
    else { return NSSound.beep() }
  }

  private func send(_ answer: AgentAnswer, to id: UUID) {
    guard let session = AgentsDirectory.shared.session(id) else { return }
    AgentAnswerers.shared.answer(answer, for: session)
  }

  // MARK: Keys

  /// The header's filter field's keys, which it hands here.
  private func handle(_ key: AgentsKeyboard.Key) -> Bool {
    handle(key, proxy: nil)
  }

  private func handle(_ key: AgentsKeyboard.Key, proxy: ScrollViewProxy?) -> Bool {
    let shown = AgentsKeyboard.shownRows(list.sections)
    // A reply being written keeps every key: its field's own editing has them.
    let action = AgentsKeyboard.action(
      for: key, rows: shown, selected: selected, filter: list.filter,
      inFilter: focus == .filter, replying: replying != nil)
    switch action {
    case .pass:
      return false
    case .nothing:
      return true
    case .select(let id):
      select(id, proxy: proxy)
    case .focusList(let id):
      focus = .list
      select(id, proxy: proxy)
    case .open(let id):
      returnKey(id)
    case .answer(let answer, let id):
      send(answer, to: id)
    case .reply(let id):
      openReply(id, proxy: proxy)
    case .type(let text):
      list.filter += text
      focus = .filter
      AgentsTabKeys.moveCaretToEnd()
    case .clearFilter:
      list.filter = ""
    }
    return true
  }

  /// Lets go of the reply's hold on the keys once the list or the filter has them, or its row has
  /// gone (`AgentsKeyboard.replying`). Only a change of `focus` says the tab took them: the reply
  /// field isn't one of its places, so while it has the keys `focus` still names where they were
  /// before, and a re-sort reading that would hand a digit typed in a reply to the list.
  private func repairReplying(shown: [UUID]? = nil) {
    let ids = shown ?? AgentsKeyboard.shownRows(list.sections).map(\.id)
    let tookKeys = shown == nil && focus != nil
    let kept = AgentsKeyboard.replying(replying, tabHasFocus: tookKeys, shown: ids)
    if kept != replying { replying = kept }
  }

  /// Whether the list has the keys, for the selected row's ring: neither the filter nor a reply
  /// field has them. Not `focus == .list`: after the filter handed the keys back, ↑↓ still moved
  /// the selection but `focus` no longer read `.list`, and the ring went grey. And the reply field
  /// isn't one of `focus`'s places, so `focus` still says the list while one has the keys. Focus
  /// elsewhere in the window (the sidebar) leaves the ring in the accent.
  private var listHasKeys: Bool { focus != .filter && replying == nil }

  /// Gives the list the keys back from a reply field. `focus` never left `.list` while the field
  /// had them (it isn't one of its places), so setting it again would change nothing and leave the
  /// keys with no one: it goes through nil first, and comes back a turn later.
  private func focusList() {
    focus = nil
    DispatchQueue.main.async { focus = .list }
  }

  /// Opens `id`'s reply field, which takes the keys as it appears, and closes any other.
  private func openReply(_ id: UUID, proxy: ScrollViewProxy?) {
    withAnimation(rowAnimation) { replyOpen = id }
    select(id, proxy: proxy)
  }

  private func closeReply(_ id: UUID) {
    guard replyOpen == id else { return }
    withAnimation(rowAnimation) { replyOpen = nil }
  }

  private func select(_ id: UUID?, proxy: ScrollViewProxy?) {
    selected = id
    guard let id, let proxy else { return }
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { proxy.scrollTo(id) }
  }
}

/// Where the Agents tab's keys go.
enum AgentsTabFocus: Hashable {
  case list, filter
}

/// The Agents tab's measurements, from the prototype's variant A, so every row lines up by
/// construction: each column's first line is `firstLine` tall, and the action line starts under
/// the title column.
enum AgentsTabMetrics {
  /// The header's inset from the tab's edges, which the group headings' text shares.
  static let headerInset: CGFloat = 20
  /// A group's inset from the tab's edges.
  static let groupInset: CGFloat = 12
  /// A group heading's text, in from its group's edge: under the header's title.
  static let headingInset: CGFloat = headerInset - groupInset
  /// A row's padding.
  static let rowVertical: CGFloat = 9
  static let rowHorizontal: CGFloat = 10
  static let rowRadius: CGFloat = 9
  /// The status mark's column.
  static let markColumn: CGFloat = 20
  static let markSize: CGFloat = 18
  /// Between a row's columns.
  static let columnGap: CGFloat = 12
  /// The time column, right-aligned.
  static let timeColumn: CGFloat = 64
  /// An Ended or Running elsewhere row's time column: room for the compact Resume and for the
  /// longest time it words ("26 Nov 2025"), whichever is shown, so the first line truncates
  /// before it and nothing moves as Resume takes the time's place. A longer word (another
  /// language's) widens only its own row's column (`AgentsEndedTimeColumn`).
  static let endedTimeColumn: CGFloat = 80
  /// A row's first line: the tile, the title, the meta chips and the time, centred on it.
  static let firstLine: CGFloat = 18
  /// Where the action line starts: under the title column.
  static let actionLeading: CGFloat = markColumn + columnGap
  static let listBottomInset: CGFloat = 12
}

/// A 1 px rule in the theme's border colour.
struct Hairline: View {
  @Environment(\.themeTokens) private var tokens
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    Rectangle().fill(tokens.border).frame(height: 1 / displayScale)
  }
}

/// Turns a key press into the Agents tab's keys.
enum AgentsTabKeys {
  static func key(_ press: KeyPress) -> AgentsKeyboard.Key? {
    if !press.modifiers.isDisjoint(with: [.command, .control, .option]) { return nil }
    switch press.key {
    case .upArrow: return .up
    case .downArrow: return .down
    case .return: return .return
    case .escape: return .escape
    case .tab: return press.modifiers.contains(.shift) ? nil : .tab
    default: break
    }
    let text = press.characters
    if text.count == 1, let digit = text.first?.wholeNumberValue, text.first?.isASCII == true {
      return .digit(digit)
    }
    guard !text.isEmpty,
      text.unicodeScalars.allSatisfy({
        !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
      })
    else { return nil }
    return .text(text)
  }

  /// The filter field, focused by typing on the list, selects what it holds: the caret goes after
  /// it, so the next key types on rather than over it. Once the field has the keys, a turn later;
  /// or, should the next key reach the field first, as it arrives (`caretBeforeNextKey`).
  @MainActor
  static func moveCaretToEnd() {
    caretPending = true
    DispatchQueue.main.async { caretBeforeNextKey() }
  }

  @MainActor private static var caretPending = false

  /// Puts the caret at the end of the filter, if typing on the list just focused it.
  @MainActor
  static func caretBeforeNextKey() {
    guard caretPending, let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
    caretPending = false
    editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
  }
}

// MARK: - Header

/// The tab's sticky header: "Agents", the status counts, By status / By project and the filter. On
/// a narrow tab the controls go to a line of their own.
struct AgentsTabHeader: View {
  let counts: [AgentStatusGroup: Int]
  @Binding var grouping: AgentsList.Grouping
  @Binding var filter: String
  var focus: FocusState<AgentsTabFocus?>.Binding
  let onKey: (AgentsKeyboard.Key) -> Bool

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: Spacing.l) {
        title
        AgentsTabCounts(counts: counts)
        Spacer(minLength: Spacing.l)
        controls
      }
      VStack(alignment: .leading, spacing: Spacing.m) {
        HStack(spacing: Spacing.l) {
          title
          AgentsTabCounts(counts: counts)
        }
        HStack(spacing: Spacing.l) {
          controls
        }
      }
    }
    .padding(.top, 14)
    .padding(.bottom, 10)
    .padding(.horizontal, AgentsTabMetrics.headerInset)
  }

  private var title: some View {
    Text("Agents")
      .font(.system(size: 17, weight: .semibold))
      .kerning(-0.17)
      .accessibilityAddTraits(.isHeader)
      .fixedSize()
  }

  @ViewBuilder private var controls: some View {
    Picker("Group", selection: $grouping) {
      ForEach(AgentsList.Grouping.allCases, id: \.self) { grouping in
        Text(grouping.title).tag(grouping)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .controlSize(.small)
    .fixedSize()
    .help("Group the coding agents by what they're doing, or by project")
    .accessibilityIdentifier("agents.grouping")
    AgentsFilterField(text: $filter, focus: focus, onKey: onKey)
  }
}

/// How many coding agents need you, failed, work and finished, each after its mark.
struct AgentsTabCounts: View {
  let counts: [AgentStatusGroup: Int]
  @Environment(\.themeTokens) private var tokens

  private static let shown: [AgentStatusGroup] = [.needsYou, .failed, .working, .finished]

  static func words(_ group: AgentStatusGroup, _ count: Int) -> String {
    let agents = count == 1 ? "1 coding agent" : "\(count) coding agents"
    switch group {
    case .needsYou: return count == 1 ? "\(agents) needs you" : "\(agents) need you"
    case .failed: return "\(agents) reported an error"
    case .working: return count == 1 ? "\(agents) is working" : "\(agents) are working"
    case .finished: return "\(agents) finished a turn you haven't seen"
    case .idle, .ended: return agents
    }
  }

  var body: some View {
    HStack(spacing: Spacing.l) {
      ForEach(Self.shown.filter { (counts[$0] ?? 0) > 0 }, id: \.self) { group in
        let count = counts[group] ?? 0
        HStack(spacing: 5) {
          AgentStatusMark(group: group, size: 12)
          // "2 need you": the group's name agrees with its count.
          Text(
            "\(count) \(group == .needsYou && count != 1 ? "need you" : group.title.lowercased())"
          )
          .font(.system(size: 12).monospacedDigit())
          .foregroundStyle(tokens.fgMuted)
        }
        .fixedSize()
        .help(Self.words(group, count))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.words(group, count))
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("agents.counts")
  }
}

/// The filter field: a magnifier, the field, and a clear button while it holds anything.
struct AgentsFilterField: View {
  @Binding var text: String
  var focus: FocusState<AgentsTabFocus?>.Binding
  let onKey: (AgentsKeyboard.Key) -> Bool
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: Spacing.s) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tokens.fgDim)
        .accessibilityHidden(true)
      TextField("Filter", text: $text)
        .textFieldStyle(.plain)
        .font(.system(size: 12.5))
        .focused(focus, equals: .filter)
        .onKeyPress(phases: .down) { press in
          AgentsTabKeys.caretBeforeNextKey()
          let key: AgentsKeyboard.Key? =
            switch press.key {
            case .downArrow: .down
            case .return: .return
            case .escape: .escape
            default: nil
            }
          guard let key, press.modifiers.isDisjoint(with: [.command, .control, .option]) else {
            return .ignored
          }
          return onKey(key) ? .handled : .ignored
        }
        .accessibilityIdentifier("agents.filter")
      if !text.isEmpty {
        Button {
          text = ""
          focus.wrappedValue = .filter
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 11))
            .foregroundStyle(tokens.fgDim)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Clear the filter (Escape)")
        .accessibilityLabel("Clear the filter")
        .accessibilityIdentifier("agents.filter.clear")
      }
    }
    .padding(.horizontal, Spacing.m)
    .frame(width: 200, height: 26)
    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tokens.hover))
    .overlay(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .strokeBorder(focus.wrappedValue == .filter ? tokens.accent : .clear, lineWidth: 1.5)
    )
    .contentShape(Rectangle())
    .onTapGesture { focus.wrappedValue = .filter }
    .help(
      "Filter by title, project, workroom, terminal, program, message or prompt. Type anywhere in "
        + "the list to start.")
  }
}

// MARK: - Groups

/// A group's heading: its name in capitals, how many it has, a hairline to the edge, and Clear
/// All on Finished. Clicking it folds the group; Idle and Ended start folded.
struct AgentsTabSectionHeading: View {
  let section: AgentsList.Section
  let isFirst: Bool
  /// How many it lists: its rows, and for Ended its past conversations too.
  var count: Int?
  /// What the group lists, before what a click does, in the heading's tooltip; nil says only
  /// what a click does.
  var help: String?
  let toggle: () -> Void
  let clearAll: () -> Void
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  private var shownCount: Int { count ?? section.rows.count }

  private var headingHelp: String {
    let action = section.isCollapsed ? "Show \(section.title)" : "Hide \(section.title)"
    guard let help else { return action }
    return "\(help). Click to \(section.isCollapsed ? "show" : "hide") them."
  }

  var body: some View {
    HStack(spacing: Spacing.m) {
      Button(action: toggle) {
        HStack(spacing: Spacing.m) {
          Text(section.title.uppercased())
            .font(.system(size: 11.5, weight: .semibold))
            .kerning(0.46)
            .foregroundStyle(tokens.fgMuted)
          Text("\(shownCount)")
            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
            .foregroundStyle(tokens.fgDim)
          Image(systemName: "chevron.right")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(tokens.fgDim)
            .rotationEffect(.degrees(section.isCollapsed ? 0 : 90))
            .opacity(hovered || section.isCollapsed ? 1 : 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .fixedSize()
      .help(headingHelp)
      .accessibilityLabel("\(section.title), \(shownCount)")
      .accessibilityValue(section.isCollapsed ? "collapsed" : "expanded")
      .accessibilityHint(
        section.isCollapsed ? "Shows its coding agents" : "Hides its coding agents"
      )
      .accessibilityAddTraits(.isHeader)
      .accessibilityIdentifier("agents.section.\(section.id)")
      Hairline()
      if section.offersClearAll {
        let ended = section.status == .ended
        Button("Clear All", action: clearAll)
          .buttonStyle(AgentsHeadingButtonStyle())
          .help(
            ended
              ? "Remove every ended session whose terminal has closed. Past conversations stay, "
                + "as their transcripts do."
              : "Mark every finished coding agent as seen. They move to Idle."
          )
          .accessibilityIdentifier(ended ? "agents.clearEnded" : "agents.clearFinished")
      }
    }
    .padding(.top, isFirst ? 16 : 20)
    .padding(.bottom, Spacing.s)
    .padding(.horizontal, AgentsTabMetrics.groupInset + AgentsTabMetrics.headingInset)
    .onHover { hovered = $0 }
  }
}

/// A heading's text button: dim until the pointer is on it.
private struct AgentsHeadingButtonStyle: ButtonStyle {
  @Environment(\.themeTokens) private var tokens
  @State private var hovered = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(hovered ? tokens.fg : tokens.fgDim)
      .opacity(configuration.isPressed ? 0.7 : 1)
      .contentShape(Rectangle())
      .onHover { hovered = $0 }
  }
}

// MARK: - Empty states

/// No coding agent is running anywhere the app can see.
struct AgentsTabEmptyState: View {
  var body: some View {
    VStack(spacing: Spacing.xl) {
      MessageState(
        "No coding agents running", systemImage: AgentsIcon.systemImage,
        detail:
          "Start Claude Code or Codex in any terminal and it shows here: what it's doing, how long "
          + "it's been at it, and anything it needs from you."
      )
      .fixedSize(horizontal: false, vertical: true)
      AgentsHookOffer()
    }
    .frame(maxWidth: 420)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("agents.empty")
  }
}

/// The filter matches no row.
struct AgentsTabNoMatches: View {
  let filter: String
  let clear: () -> Void

  var body: some View {
    VStack(spacing: Spacing.m) {
      MessageState(
        "No coding agents match “\(filter)”", systemImage: "magnifyingglass",
        detail: "The filter looks in titles, projects, workrooms, terminals, programs and prompts."
      )
      .fixedSize(horizontal: false, vertical: true)
      Button("Clear Filter", action: clear)
        .controlSize(.small)
        .help("Show every coding agent again")
        .accessibilityIdentifier("agents.noMatches.clear")
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("agents.noMatches")
  }
}
