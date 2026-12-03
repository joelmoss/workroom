import DesignSystem
import SwiftUI
import WorkroomDomain

// The Agents tab's Ended group (#772): ended sessions, then every past conversation the hosts'
// daemons find in the programs' own transcripts, each with Resume in place of its time while the
// pointer is on it (`AgentsEndedTimeColumn`); and Running elsewhere, the past conversations still
// running in a terminal outside Workroom, with no Resume. No row acts on a transcript file. Past
// rows aren't in the keyboard's selection (`AgentsKeyboard`), which moves through the rows with a
// session. Every text a transcript or a hook gave is drawn as plain text (`Text(verbatim:)` or a
// `String` value), never as Markdown or a link.

// MARK: - Ended rows

/// Resume: a new terminal running the conversation's program's resume command, in its workroom
/// or, with none, a standalone one in its folder (`AgentResumeOffer`).
struct AgentsResumeButton: View {
  let program: AgentProgram
  let offer: AgentResumeOffer
  let isRemote: Bool
  /// Where its conversation runs again, if it does (`AgentsList.runningPlace`): off, since resuming
  /// it would run it twice, saying where.
  var running: AgentRunningPlace?
  let identifier: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: "arrow.counterclockwise").font(.system(size: 9, weight: .semibold))
        Text("Resume")
      }
    }
    // Compact: it takes a row's time column, as tall as the row's first line.
    .buttonStyle(AgentActionButtonStyle(kind: .secondary, compact: true))
    .disabled(running != nil || !offer.isAvailable)
    .help(
      running.map(AgentsPastRowView.runningHelp) ?? offer.help(program: program, isRemote: isRemote)
    )
    .accessibilityIdentifier(identifier)
  }
}

/// An Ended row's context menu: Resume, the resume command and session id, and Clear for one the
/// app keeps.
struct AgentsEndedMenu: View {
  let row: AgentRow
  let ended: AgentEndedInfo
  let canResume: Bool
  var canOpenInNewWindow = false
  let actions: AgentsRowActions

  var body: some View {
    Button {
      actions.resume()
    } label: {
      Label("Resume", systemImage: "arrow.counterclockwise")
    }
    .disabled(!canResume)
    if !ended.isRecorded {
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
      .disabled(!canOpenInNewWindow)
      Button {
        actions.clearStatus()
      } label: {
        Label("Clear Status", systemImage: "hand.raised.slash")
      }
      .disabled(row.isStale)
    }
    Divider()
    AgentsConversationMenuItems(conversation: ended.conversation, fallbackCWD: nil)
    Divider()
    Button {
      actions.showWorkroom()
    } label: {
      Label("Show Workroom", systemImage: "sidebar.left")
    }
    .disabled(row.place.workroom == nil || ended.isRecorded)
    if ended.isRecorded {
      Button {
        actions.clear()
      } label: {
        Label("Clear", systemImage: "xmark.circle")
      }
    }
  }
}

/// The menu items every ended or past conversation has: Copy Resume Command and Copy Session ID.
/// One running elsewhere has no Copy Resume Command (`offersResume`), since resuming it would run
/// it twice.
struct AgentsConversationMenuItems: View {
  let conversation: AgentConversation
  let fallbackCWD: String?
  var offersResume = true

  var body: some View {
    if offersResume {
      Button {
        if !AgentTranscripts.copyResumeCommand(conversation, fallbackCWD: fallbackCWD) {
          NSSound.beep()
        }
      } label: {
        Label("Copy Resume Command", systemImage: "doc.on.doc")
      }
      .disabled(AgentResumeCommand(conversation, fallbackCWD: fallbackCWD) == nil)
    }
    Button {
      AgentTranscripts.copySessionID(conversation)
    } label: {
      Label("Copy Session ID", systemImage: "number")
    }
  }
}

/// A row's named accessibility actions: Go to Terminal for a live one, Resume and Clear for one
/// whose terminal has ended.
struct AgentsRowAccessibilityActions: ViewModifier {
  let row: AgentRow
  let canResume: Bool
  let actions: AgentsRowActions

  func body(content: Content) -> some View {
    if row.isRecordedEnded {
      content
        .accessibilityAction(named: "Resume") { if canResume { actions.resume() } }
        .accessibilityAction(named: "Clear", actions.clear)
    } else if row.ended != nil {
      content
        .accessibilityAction(named: "Go to Terminal", actions.open)
        .accessibilityAction(named: "Resume") { if canResume { actions.resume() } }
    } else {
      content
        .accessibilityAction(named: "Go to Terminal", actions.open)
        .accessibilityAction(named: "Reply") { if row.takesReply { actions.toggleReply() } }
    }
  }
}

// MARK: - Past conversations

/// One past conversation (#772): its program, title (or first prompt), folder, then its
/// workroom, branch, model and message count, and its first prompt. Its right-hand column says
/// when it was last updated, and holds Resume instead while the pointer is on the row.
///
/// One running in a terminal outside Workroom (Running elsewhere) has no Resume, in its time
/// column, context menu or accessibility actions, since resuming it would run it twice; its
/// right-hand column says when it was last active, always.
struct AgentsPastRowView: View, Equatable {
  let row: AgentPastRow
  /// What its Resume would do, or why it can't (`AgentsNavigator.resumeOffer`).
  let offer: AgentResumeOffer
  /// When the list was last read: the time column says when it was last active as of this.
  let now: Date
  let resume: () -> Void
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  private typealias M = AgentsTabMetrics

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.row == rhs.row && lhs.offer == rhs.offer && lhs.now == rhs.now
  }

  private var canResume: Bool { row.offersResume && offer.isAvailable }

  /// Running elsewhere's: no Resume at all, and a terminal for its mark.
  private var isRunningElsewhere: Bool { row.placement == .runningElsewhere }

  /// Ended's while its conversation runs in a Workroom terminal with no row of its own yet
  /// (#871): Resume is there, but off, saying where it runs.
  private var runningInWorkroom: AgentRunningPlace? {
    row.placement == .inWorkroom ? row.runningPlace : nil
  }

  /// What Running elsewhere's rows say of themselves in their tooltip, and an Ended row's Resume
  /// says while its conversation runs elsewhere.
  static let runningElsewhereHelp = "Running in a terminal outside Workroom. Resume it there."

  /// What an Ended row's Resume says while its conversation runs again in another Workroom
  /// terminal (#844).
  static let runningInWorkroomHelp = "Running again in a Workroom terminal. Resume it there."

  /// What an Ended row's Resume says while its conversation runs again at `place`.
  static func runningHelp(_ place: AgentRunningPlace) -> String {
    switch place {
    case .elsewhere: runningElsewhereHelp
    case .workroom: runningInWorkroomHelp
    }
  }

  var body: some View {
    HStack(alignment: .top, spacing: M.columnGap) {
      Image(systemName: isRunningElsewhere ? "terminal" : "clock.arrow.circlepath")
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(tokens.fgDim)
        .frame(width: M.markColumn, height: M.firstLine)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: Spacing.m) {
          AgentProgramTile(program: row.program, size: M.firstLine)
          Text(verbatim: row.heading)
            .font(.system(size: 13, weight: row.title == nil ? .medium : .semibold))
            .foregroundStyle(
              row.title == nil && row.firstPrompt == nil ? tokens.fgMuted : tokens.fg
            )
            .lineLimit(1)
            .truncationMode(.tail)
          Text(verbatim: row.cwdLine)
            .font(.system(size: 12))
            .foregroundStyle(tokens.fgDim)
            .lineLimit(1)
            .truncationMode(.middle)
            .layoutPriority(1)
            .help(row.cwdLine)
        }
        .frame(height: M.firstLine)
        // After a glyph in the column every row's second line has, so its text lines up with
        // the prompt under it and the live rows' lines above.
        HStack(spacing: Spacing.s) {
          Image(systemName: "text.bubble")
            .font(.system(size: 9.5))
            .foregroundStyle(tokens.fgDim)
            .frame(width: 11, height: 11)
            .accessibilityHidden(true)
          Text(verbatim: row.metaLine)
            .font(.system(size: 11.5))
            .foregroundStyle(tokens.fgMuted)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityIdentifier("agents.past.meta")
        }
        if let prompt = row.firstPrompt, row.title != nil {
          AgentsPastPrompt(prompt: prompt)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      // Resume takes the time's place while the pointer is on the row; a running one has none.
      AgentsEndedTimeColumn(
        date: row.updatedAt, now: now, isRunning: isRunningElsewhere,
        showsResume: hovered && !isRunningElsewhere
      ) {
        if !isRunningElsewhere {
          AgentsResumeButton(
            program: row.program, offer: offer, isRemote: row.conversation.host != .local,
            running: runningInWorkroom, identifier: "agents.past.resume", action: resume)
        }
      }
    }
    .padding(.vertical, M.rowVertical)
    .padding(.horizontal, M.rowHorizontal)
    .background(
      RoundedRectangle(cornerRadius: M.rowRadius, style: .continuous)
        .fill(hovered ? tokens.hover : .clear)
    )
    .contentShape(RoundedRectangle(cornerRadius: M.rowRadius, style: .continuous))
    .onHover { hovered = $0 }
    .contextMenu {
      if !isRunningElsewhere {
        Button(action: resume) {
          Label("Resume", systemImage: "arrow.counterclockwise")
        }
        .disabled(!canResume)
        Divider()
      }
      AgentsConversationMenuItems(
        conversation: row.conversation, fallbackCWD: nil, offersResume: row.offersResume)
    }
    .help(tooltip)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(accessibilityLabel)
    .modifier(
      AgentsPastResumeAction(offered: !isRunningElsewhere, canResume: canResume, resume: resume)
    )
    .accessibilityIdentifier(
      isRunningElsewhere
        ? "agents.running.row.\(row.conversation.sessionID)"
        : "agents.past.row.\(row.conversation.sessionID)")
  }

  /// What the row says of itself, first in its tooltip and in its accessibility label.
  private var state: (tooltip: String, label: String) {
    switch row.placement {
    case .ended:
      ("\(row.program.name) conversation, ended", "past conversation")
    case .runningElsewhere:
      (Self.runningElsewhereHelp, "running in a terminal outside Workroom")
    case .inWorkroom:
      (Self.runningInWorkroomHelp, "running again in a Workroom terminal")
    }
  }

  private var tooltip: String {
    var lines = [state.tooltip, row.heading, row.cwdLine]
    if let updated = row.updatedAt {
      lines.append(
        "\(isRunningElsewhere ? "Last active" : "Last updated") \(AgentLastActive.full(updated))")
    }
    return lines.joined(separator: "\n")
  }

  private var accessibilityLabel: String {
    var parts = [row.program.name, row.heading, state.label, row.cwdLine, row.metaLine]
    if let updated = row.updatedAt {
      let words = AgentLastActive.words(updated, now: now)
      parts.append("\(isRunningElsewhere ? "last active" : "last updated") \(words)")
    }
    return parts.joined(separator: ", ")
  }
}

/// A past row's Resume accessibility action, which one running elsewhere doesn't have.
private struct AgentsPastResumeAction: ViewModifier {
  let offered: Bool
  let canResume: Bool
  let resume: () -> Void

  func body(content: Content) -> some View {
    if offered {
      content.accessibilityAction(named: "Resume") { if canResume { resume() } }
    } else {
      content
    }
  }
}

/// A past conversation's first prompt, under its title: one dim line, all of it in the tooltip.
struct AgentsPastPrompt: View {
  let prompt: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
      Image(systemName: "quote.opening")
        .font(.system(size: 8, weight: .semibold))
        .foregroundStyle(tokens.fgDim)
        .frame(width: 11)
      Text(verbatim: prompt)
        .font(.system(size: 11.5))
        .foregroundStyle(tokens.fgDim)
        .lineLimit(1)
        .truncationMode(.tail)
    }
    .help("First prompt: \(prompt)")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("First prompt: \(prompt)")
  }
}

/// When an ended or past conversation was last updated, or one running elsewhere was last
/// active, in the time column: "5m ago", "Yesterday", "26 Nov" (`AgentLastActive`), as of `now`,
/// the time the list was last read, so it never ticks on its own.
struct AgentsUpdatedLabel: View {
  let date: Date?
  let now: Date
  /// Running elsewhere: its tooltip says when it was last active.
  var isRunning = false
  var identifier = "agents.past.time"
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    if let date {
      let words = AgentLastActive.words(date, now: now)
      Text(verbatim: words)
        .font(.system(size: 11.5).monospacedDigit())
        .foregroundStyle(tokens.fgDim)
        .lineLimit(1)
        .fixedSize()
        .help("\(isRunning ? "Last active" : "Last updated") \(AgentLastActive.full(date))")
        .accessibilityLabel("\(isRunning ? "Last active" : "Last updated") \(words)")
        .accessibilityIdentifier(identifier)
    }
  }
}

/// An Ended row's time column: when it was last active, and in the same place, while the row is
/// hovered or selected (`showsResume`), its Resume, which fades in as the time fades out. Both
/// are always laid out, the hidden one at no opacity, so the column is as wide as the wider of
/// them (and never narrower than `endedTimeColumn`, which keeps the rows' columns in line):
/// nothing overlaps and nothing moves on hover. Kept in the tree while hidden, so VoiceOver and
/// the UI tests find it either way; only a shown one takes clicks.
struct AgentsEndedTimeColumn<Resume: View>: View {
  let date: Date?
  let now: Date
  var isRunning = false
  var identifier = "agents.past.time"
  let showsResume: Bool
  @ViewBuilder let resume: () -> Resume
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private typealias M = AgentsTabMetrics

  var body: some View {
    ZStack(alignment: .trailing) {
      AgentsUpdatedLabel(date: date, now: now, isRunning: isRunning, identifier: identifier)
        .opacity(showsResume ? 0 : 1)
      resume()
        .opacity(showsResume ? 1 : 0)
        .allowsHitTesting(showsResume)
    }
    .fixedSize()
    .frame(minWidth: M.endedTimeColumn, alignment: .trailing)
    .frame(height: M.firstLine)
    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showsResume)
  }
}

/// Under the past conversations: that they are being read, that a host is still looking, that
/// there are none, Show More, or that a host couldn't be asked.
struct AgentsPastFooter: View {
  let past: AgentsPastSessions
  let shownCount: Int
  let filter: String
  @Environment(\.themeTokens) private var tokens

  private typealias M = AgentsTabMetrics

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.s) {
      if past.phase == .loading && shownCount == 0 {
        HStack(spacing: Spacing.s) {
          ProgressView().controlSize(.small)
          Text("Looking through Claude Code and Codex transcripts…")
        }
        .accessibilityIdentifier("agents.past.loading")
      } else if past.looking {
        // A host was still reading when it answered: never "none" yet, and asked again soon.
        HStack(spacing: Spacing.s) {
          ProgressView().controlSize(.small)
          Text("Looking…")
        }
        .help(
          "Still reading Claude Code and Codex transcripts. A slow or network disk can take a "
            + "while. More are listed as they're found, checked every few seconds."
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Still looking through Claude Code and Codex transcripts")
        .accessibilityIdentifier("agents.past.looking")
      } else if past.phase == .loaded && shownCount == 0 {
        Text(verbatim: emptyLine)
          .accessibilityIdentifier("agents.past.empty")
      }
      if !past.unreachable.isEmpty {
        Text(
          past.unreachable.count == 1
            ? "A host couldn't be asked for its conversations. It's asked again shortly."
            : "\(past.unreachable.count) hosts couldn't be asked for their conversations. "
              + "They're asked again shortly.")
      }
      if past.canShowMore {
        Button("Show More", action: past.showMore)
          .buttonStyle(AgentActionButtonStyle(kind: .ghost))
          .help("List older conversations too")
          .accessibilityIdentifier("agents.past.showMore")
      }
    }
    .font(.system(size: 12))
    .foregroundStyle(tokens.fgDim)
    .padding(.leading, M.rowHorizontal + M.actionLeading)
    .padding(.vertical, Spacing.s)
  }

  private var emptyLine: String {
    if !filter.trimmingCharacters(in: .whitespaces).isEmpty {
      return "No past conversations match “\(filter)”."
    }
    return "No past Claude Code or Codex conversations found."
  }
}
