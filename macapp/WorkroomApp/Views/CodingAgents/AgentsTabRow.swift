import DesignSystem
import SwiftUI
import WorkroomDomain

/// What a row of the Agents tab does, handed in by the tab.
struct AgentsRowActions {
  /// Go to Terminal: the click on the row, ↩, and the context menu's item.
  let open: () -> Void
  let answer: (AgentAnswer) -> Void
  let openInNewWindow: () -> Void
  let clearStatus: () -> Void
  let showWorkroom: () -> Void
  /// The row's reply field took (true) or lost the keys: the tab's own keys stand aside meanwhile.
  var replyFocus: (Bool) -> Void = { _ in }
  /// Escape in the reply field: it closes, and the list takes the keys back.
  var replyEscape: () -> Void = {}
  /// The Reply button and menu item: opens the row's reply field with the keys, or closes it.
  var toggleReply: () -> Void = {}
  /// An Ended row's Resume (#772): a new terminal in its workroom running its resume command.
  var resume: () -> Void = {}
  /// Clear on an ended row the app keeps: it leaves the list.
  var clear: () -> Void = {}
}

/// One row of the Agents tab (variant A): the status mark, then a column of the program tile, the
/// task title and where it runs, the right-now line, the last prompt and the subagents, then the
/// meta column and the time. A waiting row is tinted and has the action line: its answers, the
/// first primary and each of the first three with its key; a failed row, and a waiting one with
/// no answer to give here, has none. Clicking anywhere else on it goes to its terminal, as ↩ and
/// its menu's Go to Terminal do.
///
/// Equatable on what it draws, so the tab re-running for one row's change re-runs no other.
struct AgentsTabRow: View, Equatable {
  let row: AgentRow
  /// Its workroom's sidebar row, whose VCS status its change chips read.
  let workroomRow: SidebarID?
  let isSelected: Bool
  let listHasFocus: Bool
  /// Its reply field is open (Tab, or the Reply button): shut, a row is as tall as what it shows.
  var isReplyOpen = false
  let canOpenInNewWindow: Bool
  /// What an Ended row's Resume would do, or why it can't (`AgentsNavigator.resumeOffer`).
  var resumeOffer: AgentResumeOffer = .unavailable(.noCommand)
  /// Where an Ended row's conversation runs again, if it does (`AgentsList.runningPlace`): Resume
  /// is off, and says where.
  var running: AgentRunningPlace?
  /// When the tab last read the past conversations: an Ended row says when it was last active as
  /// of this, so it is drawn again with each read rather than ticking. nil: as of now.
  var now: Date?
  let actions: AgentsRowActions
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.row == rhs.row && lhs.workroomRow == rhs.workroomRow && lhs.isSelected == rhs.isSelected
      && lhs.listHasFocus == rhs.listHasFocus && lhs.isReplyOpen == rhs.isReplyOpen
      && lhs.canOpenInNewWindow == rhs.canOpenInNewWindow && lhs.resumeOffer == rhs.resumeOffer
      && lhs.running == rhs.running && lhs.now == rhs.now
  }

  /// An Ended row's conversation can be resumed now.
  private var canResume: Bool { running == nil && resumeOffer.isAvailable }

  /// The time column: a live row's time in its state, ticking; an ended one's when it was last
  /// active as of `now` (`AgentLastActive`), with Resume in its place while the row is hovered or
  /// selected, so the keys reach it too.
  @ViewBuilder private var timeColumn: some View {
    if row.ended != nil {
      AgentsEndedTimeColumn(
        date: row.since, now: now ?? Date(), identifier: "agents.row.time",
        showsResume: hovered || isSelected
      ) {
        AgentsResumeButton(
          program: row.program, offer: resumeOffer, isRemote: row.host != .local,
          running: running, identifier: "agents.row.resume",
          action: actions.resume)
      }
    } else {
      AgentTimeLabel(since: row.since)
        .frame(width: M.timeColumn, height: M.firstLine, alignment: .trailing)
    }
  }

  private typealias M = AgentsTabMetrics

  /// A live row's action line: its answers, or the request's details. Going to its terminal is
  /// the click on the row, so a row with neither has no line.
  private var hasActionLine: Bool { !row.answers.isEmpty || row.request != nil }

  /// The row's tooltip, saying what a click does: one the app keeps has no terminal to go to.
  private var help: String {
    row.isRecordedEnded ? row.tooltip : row.tooltip + "\nClick to go to its terminal (↩)"
  }
  /// The reply field shows: opened, on a row that isn't ended. A request that arrives while it's
  /// open leaves it, off, with its note, rather than pull it from under the user's fingers.
  private var showsReply: Bool { isReplyOpen && row.group != .ended }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // The click that goes to the terminal covers the row but its reply field: a tap gesture
      // over a text field would take the click meant to focus it, and a click on a field that is
      // off must do nothing rather than open the terminal.
      VStack(alignment: .leading, spacing: 0) {
        HStack(alignment: .top, spacing: M.columnGap) {
          AgentStatusMark(group: row.group, stale: row.isStale, size: M.markSize)
            .frame(width: M.markColumn, height: M.firstLine)
          details
            .frame(maxWidth: .infinity, alignment: .leading)
          meta
            .frame(height: M.firstLine)
          timeColumn
        }
        // An ended row's Resume is in its time column, so only a live one has an action line.
        if row.ended == nil, hasActionLine {
          AgentsRowActionLine(row: row, actions: actions)
            .padding(.leading, M.actionLeading)
            .padding(.top, Spacing.s)
        }
      }
      .padding(.top, M.rowVertical)
      .padding(.horizontal, M.rowHorizontal)
      .padding(.bottom, showsReply ? 0 : M.rowVertical)
      .contentShape(Rectangle())
      .onTapGesture(perform: actions.open)
      // An ended conversation takes no reply: its program is gone, and words typed into its
      // terminal would go to the shell.
      if showsReply {
        AgentReplyField(
          sessionID: row.id, programName: row.program.name, isHeld: row.request != nil,
          identifierPrefix: "agents.row", takesFocusOnAppear: true,
          onFocusChange: actions.replyFocus, onEscape: actions.replyEscape
        )
        .padding(.leading, M.rowHorizontal + M.actionLeading)
        .padding(.trailing, M.rowHorizontal + M.timeColumn + M.columnGap)
        .padding(.top, Spacing.s)
        .padding(.bottom, M.rowVertical)
        .transition(.opacity)
      }
    }
    .background(background)
    .overlay(selectionRing)
    .contentShape(RoundedRectangle(cornerRadius: M.rowRadius, style: .continuous))
    .onHover { hovered = $0 }
    .contextMenu { menu }
    .help(help)
    .accessibilityElement(children: .contain)
    .agentRowAccessibility(row)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    .accessibilityHint(row.isRecordedEnded ? "Its terminal has ended" : "Goes to its terminal")
    .modifier(AgentsRowAccessibilityActions(row: row, canResume: canResume, actions: actions))
    .accessibilityIdentifier("agents.row.\(row.id.uuidString)")
  }

  // MARK: Columns

  private var details: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: Spacing.m) {
        AgentProgramTile(program: row.program, size: M.firstLine)
        Text(row.title.text)
          .font(.system(size: 13, weight: row.title.isWeak ? .medium : .semibold))
          .foregroundStyle(row.title.isWeak ? tokens.fgMuted : tokens.fg)
          .lineLimit(1)
          .truncationMode(.tail)
          .accessibilityIdentifier("agents.row.title")
        row.place.styledLine
          .font(.system(size: 12))
          .foregroundStyle(tokens.fgDim)
          .lineLimit(1)
          .truncationMode(.middle)
          .layoutPriority(1)
      }
      .frame(height: M.firstLine)
      if let rightNow = row.rightNow {
        AgentRightNowLine(rightNow: rightNow)
          .accessibilityIdentifier("agents.row.rightNow")
      }
      if let shells = row.backgroundShells {
        AgentBackgroundShellsLine(text: shells)
          .accessibilityIdentifier("agents.row.backgroundShells")
      }
      if let prompt = row.prompt {
        AgentsRowPrompt(prompt: prompt)
      }
      if !row.subagents.isEmpty {
        AgentsRowSubagents(subagents: row.subagents)
      }
    }
  }

  private var meta: some View {
    HStack(spacing: Spacing.s) {
      if !row.subagents.isEmpty { AgentSubagentDots(count: row.subagents.count) }
      AgentChangesChips(workroomRow: workroomRow)
      // Its slot is kept on every row, so the chips line up down the list.
      // An open reply keeps its button, so one a request arrived under can still be closed.
      if row.takesReply || isReplyOpen {
        AgentReplyButton(
          programName: row.program.name, isOpen: isReplyOpen,
          isShown: hovered || isSelected || isReplyOpen, action: actions.toggleReply)
      } else {
        Color.clear.frame(width: AgentReplyButton.width)
      }
    }
  }

  // MARK: Chrome

  private var tint: Color? {
    let dark = tokens.colorScheme == .dark
    switch row.group {
    case .needsYou: return tokens.warning.opacity(dark ? 0.10 : 0.09)
    case .failed: return tokens.failure.opacity(dark ? 0.09 : 0.07)
    default: return nil
    }
  }

  private var background: some View {
    let shape = RoundedRectangle(cornerRadius: M.rowRadius, style: .continuous)
    return ZStack {
      if let tint { shape.fill(tint) }
      if isSelected && tint == nil { shape.fill(tokens.surface) }
      if hovered { shape.fill(tokens.hover) }
    }
  }

  /// The selected row's ring: the accent while the list has the keys, a hairline otherwise.
  @ViewBuilder private var selectionRing: some View {
    if isSelected {
      RoundedRectangle(cornerRadius: M.rowRadius, style: .continuous)
        .strokeBorder(listHasFocus ? tokens.accent : tokens.border, lineWidth: 1.5)
    }
  }

  @ViewBuilder private var menu: some View {
    if let ended = row.ended {
      AgentsEndedMenu(
        row: row, ended: ended, canResume: canResume, canOpenInNewWindow: canOpenInNewWindow,
        actions: actions)
    } else {
      liveMenu
    }
  }

  @ViewBuilder private var liveMenu: some View {
    Button {
      actions.open()
    } label: {
      Label("Go to Terminal", systemImage: "terminal")
    }
    Button {
      actions.openInNewWindow()
    } label: {
      Label("Open in New Window", systemImage: "macwindow.badge.plus")
    }
    // A session shows in one tab at a time: one a tab shows, Go to Terminal brings forward.
    .disabled(!canOpenInNewWindow)
    Button {
      actions.toggleReply()
    } label: {
      Label(isReplyOpen ? "Close Reply" : "Reply…", systemImage: "arrowshape.turn.up.left")
    }
    .disabled(!row.takesReply && !isReplyOpen)
    Divider()
    Button {
      actions.clearStatus()
    } label: {
      Label("Clear Status", systemImage: "hand.raised.slash")
    }
    // Unreachable: the host never hears the clear, and the reconnect puts the mark back.
    .disabled(row.isStale)
    Button {
      actions.showWorkroom()
    } label: {
      Label("Show Workroom", systemImage: "sidebar.left")
    }
    .disabled(row.place.workroom == nil)
  }
}

/// A row's Reply button, at the end of its meta column: shown while the pointer is on the row, it
/// is selected or its reply is open, and in its slot either way, so nothing moves as it shows.
/// It opens the reply field with the keys, as Tab on the selected row does, and closes it again.
struct AgentReplyButton: View {
  static let width: CGFloat = 22

  let programName: String
  let isOpen: Bool
  let isShown: Bool
  let action: () -> Void
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Radius.xs, style: .continuous)
    Button(action: action) {
      Image(systemName: "arrowshape.turn.up.left")
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(isOpen || hovered ? tokens.fg : tokens.fgMuted)
        .frame(width: Self.width, height: AgentsTabMetrics.firstLine)
        .background(shape.fill(isOpen || hovered ? tokens.hover : .clear))
        .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .opacity(isShown ? 1 : 0)
    .animation(.easeOut(duration: 0.12), value: isShown)
    .help(isOpen ? "Close the reply" : "Reply to \(programName) in your own words (Tab)")
    .accessibilityLabel(isOpen ? "Close the reply" : "Reply to \(programName)")
    .accessibilityIdentifier("agents.row.replyButton")
  }
}

/// A row's last prompt: one dim line, all of it in its tooltip. It never grows under the pointer:
/// a row that grew on hover would move every row below it, answer buttons and all, as the pointer
/// left it, which is what holding the order still under the pointer is for.
struct AgentsRowPrompt: View {
  let prompt: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
      Image(systemName: "quote.opening")
        .font(.system(size: 8, weight: .semibold))
        .foregroundStyle(tokens.fgDim)
        .frame(width: 11)
      Text(prompt)
        .font(.system(size: 11.5))
        .foregroundStyle(tokens.fgDim)
        .lineLimit(1)
        .truncationMode(.tail)
    }
    .help("Last prompt: \(prompt)")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Last prompt: \(prompt)")
    .accessibilityIdentifier("agents.row.prompt")
  }
}

/// A row's subagents, one line each under its right-now line: a dot, its kind, and its tool.
struct AgentsRowSubagents: View {
  let subagents: [AgentRow.Subagent]
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach(subagents) { subagent in
        HStack(spacing: Spacing.s) {
          Circle().fill(tokens.accent).frame(width: 5, height: 5)
            .frame(width: 11)
          Text(subagent.type.isEmpty ? "Subagent" : subagent.type)
            .font(.system(size: 11))
            .foregroundStyle(tokens.fgMuted)
          Text(subagent.tool ?? "Starting")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(tokens.fgDim)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .padding(.top, 1)
    .accessibilityIdentifier("agents.row.subagents")
  }
}

/// A waiting row's action line: its answers, and the request's details.
struct AgentsRowActionLine: View {
  let row: AgentRow
  let actions: AgentsRowActions

  var body: some View {
    HStack(spacing: Spacing.s) {
      AgentAnswerButtons(
        answers: row.answers, programName: row.program.name, identifierPrefix: "agents.row",
        answer: actions.answer)
      if let request = row.request {
        AgentRequestDetailButton(request: request, identifierPrefix: "agents.row")
      }
    }
  }
}

/// The Agents rows' small buttons: 22 pt tall, the primary one in the accent, the rest raised, and
/// the ghost ones bare until the pointer is on them.
struct AgentActionButtonStyle: ButtonStyle {
  enum Kind { case primary, secondary, ghost }

  let kind: Kind
  /// As tall as a row's first line, in a smaller font: Resume in an Ended row's time column.
  var compact = false

  func makeBody(configuration: Configuration) -> some View {
    AgentActionButtonBody(kind: kind, compact: compact, configuration: configuration)
  }
}

private struct AgentActionButtonBody: View {
  let kind: AgentActionButtonStyle.Kind
  let compact: Bool
  let configuration: ButtonStyleConfiguration
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
    configuration.label
      .font(.system(size: compact ? 11 : 12))
      .foregroundStyle(foreground)
      .padding(.horizontal, compact ? 6 : 9)
      .frame(height: compact ? AgentsTabMetrics.firstLine : 22)
      .background {
        switch kind {
        case .primary:
          shape.fill(tokens.accent)
            .brightness(hovered ? 0.06 : 0)
        case .secondary:
          shape.fill(hovered ? tokens.rowHover : tokens.bg)
            .overlay(shape.strokeBorder(tokens.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 0, y: 1)
        case .ghost:
          shape.fill(hovered ? tokens.hover : .clear)
        }
      }
      .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
      .offset(y: configuration.isPressed ? 0.5 : 0)
      .contentShape(shape)
      .onHover { hovered = $0 }
      .fixedSize()
  }

  private var foreground: Color {
    switch kind {
    case .primary: tokens.accentForeground
    case .secondary: tokens.fg
    case .ghost: hovered ? tokens.fg : tokens.fgMuted
    }
  }
}
