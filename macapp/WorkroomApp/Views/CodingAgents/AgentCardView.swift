import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomVCS

// The Agents view's agent card and its peek (#922, #925): an `AgentCard`, already worded, drawn
// with the Agents tab's parts (`AgentStatusMark`, `AgentProgramTile`, `AgentTimeLabel`, the
// change chips and the answers) on the theme's tokens. It holds no logic of its own: what it says
// is `AgentCard`'s, what it shows of the screen `AgentCardScreen`'s, and when it opens, swaps,
// grows and closes `AgentCardPresenter`'s. Its window is `AgentCardWindow`.

/// What the card's controls do, handed in by its window.
struct AgentCardActions {
  /// A click on the card's body or its screen: goes to the terminal, as a click on the row does.
  let goToTerminal: () -> Void
  let answer: (AgentAnswer) -> Void
  let openPullRequest: (AgentChanges.PullRequest) -> Void
  /// The "More of the screen" bar: switches the peek.
  let togglePeek: () -> Void
}

/// The card's measurements.
enum AgentCardMetrics {
  static let padding: CGFloat = 14
  static let sectionGap: CGFloat = 10
  static let cornerRadius: CGFloat = Radius.l
  /// The screen's type, as the terminal's: 11 pt monospace.
  static let screenFont = Font.system(size: 11, design: .monospaced)
  static let screenLineSpacing: CGFloat = 2
  /// The most lines the last prompt and the final message show, before "…".
  static let textLineLimit = AgentCard.lineLimit
}

/// One agent card, or its peek.
struct AgentCardView: View {
  let card: AgentCard
  let isPeek: Bool
  let screen: AgentCardScreen
  let actions: AgentCardActions
  /// It has no live session: its terminal has ended, so there is no screen at all. Not its
  /// status: an Ended conversation whose terminal still runs (its program quit to the shell) has
  /// a screen, one that may only fail to read.
  var terminalHasEnded = false
  @Environment(\.themeTokens) private var tokens

  private typealias M = AgentCardMetrics

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: M.sectionGap) {
        AgentCardHeader(card: card)
        Text(card.title)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(tokens.fg)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityIdentifier("agents.card.title")
        if isPeek {
          peekBody
        } else {
          cardBody
        }
        AgentCardPlace(card: card)
      }
      .padding(M.padding)
      .frame(maxWidth: .infinity, alignment: .leading)
      // The body goes to the terminal; its buttons, laid over it, do only their own thing.
      .contentShape(Rectangle())
      .onTapGesture(perform: actions.goToTerminal)
      Hairline()
      AgentCardPeekBar(isPeek: isPeek, action: actions.togglePeek)
    }
  }

  // MARK: The card

  @ViewBuilder private var cardBody: some View {
    switch card.content {
    case .needsYou(let request):
      AgentCardRequest(request: request)
      screenPart
      answers(request)
    case .working(let progress, let subagents, let background):
      if let progress { AgentCardProgress(progress: progress) }
      if !subagents.isEmpty { AgentCardSubagents(subagents: subagents) }
      if !background.isEmpty {
        AgentCardBackground(
          items: background, heading: "Background subagents", identifier: "agents.card.background")
      }
      screenPart
    case .finished(let message, let changes):
      if let message { AgentCardMessage(text: message) }
      AgentCardChanges(changes: changes, open: actions.openPullRequest)
    case .idle:
      EmptyView()
    case .failed(let error):
      AgentCardError(error: error)
      screenPart
    case .ended(let message, let resume):
      if let message { AgentCardMessage(text: message) }
      if let resume {
        // Where it runs again reads as a terminal, as its row's Resume does.
        AgentCardNote(
          text: resume,
          systemImage: resume == AgentCard.resumeFromAgentsTab ? "arrow.clockwise" : "terminal")
      }
    }
    if !card.shells.isEmpty {
      AgentCardBackground(
        items: card.shells,
        heading: card.shells.count == 1 ? "Background shell" : "Background shells",
        identifier: "agents.card.shells")
    }
    if let prompt = card.prompt { AgentCardPrompt(prompt: prompt) }
  }

  @ViewBuilder private var screenPart: some View {
    if screen != .none {
      AgentCardScreenView(screen: screen, isPeek: false, isStale: card.isStale)
    }
  }

  @ViewBuilder private func answers(_ request: AgentCard.Request) -> some View {
    if request.answerInTerminal {
      AgentCardNote(text: "Answer it in its terminal", systemImage: "terminal")
        .accessibilityIdentifier("agents.card.terminalOnly")
    } else {
      // In a row while they fit the card, else one under another: a question's options can be
      // longer than the card is wide.
      ViewThatFits(in: .horizontal) {
        answerButtons(request, stacked: false)
        answerButtons(request, stacked: true)
      }
    }
  }

  private func answerButtons(_ request: AgentCard.Request, stacked: Bool) -> some View {
    AgentAnswerButtons(
      answers: request.answers, programName: card.program.name,
      identifierPrefix: "agents.card", showsKeys: false, stacked: stacked, answer: actions.answer)
  }

  // MARK: The peek

  /// The peek: the screen as it is now, a screen-height of it, and for a held request the request
  /// in full under it (its line, and its command with any cut note, as the card shows them) and
  /// its answers, so it reads in context, is answered in one place, and nothing is allowed unseen.
  @ViewBuilder private var peekBody: some View {
    AgentCardScreenView(
      screen: screen, isPeek: true, isStale: card.isStale, hasEnded: terminalHasEnded)
    if case .needsYou(let request) = card.content {
      AgentCardRequest(request: request)
      answers(request)
    }
  }
}

// MARK: Header

/// The card's first line: its status mark and status in words, how long it has been in that
/// status, and the program's tile; under it, "May be out of date" while its host's link is down.
private struct AgentCardHeader: View {
  let card: AgentCard
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.xs) {
      HStack(spacing: Spacing.s) {
        AgentStatusMark(group: card.group, stale: card.isStale, size: 14)
        Text(card.status)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(AgentStatusMark.color(card.group, in: tokens))
          .lineLimit(1)
          .accessibilityIdentifier("agents.card.status")
        AgentTimeLabel(since: card.since, font: .system(size: 11.5))
        Spacer(minLength: Spacing.s)
        AgentProgramTile(program: card.program, size: 18)
      }
      if let note = card.staleNote {
        Label(note, systemImage: "clock")
          .font(.system(size: 11))
          .foregroundStyle(tokens.fgMuted)
          .help("Its host isn't connected, so this is the last Workroom heard")
          .accessibilityIdentifier("agents.card.stale")
      }
    }
  }
}

// MARK: Needs you

/// The held request in full: its line, then its command in monospace, wrapped with no limit.
private struct AgentCardRequest: View {
  let request: AgentCard.Request
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.s) {
      Text(request.line)
        .font(.system(size: 12))
        .foregroundStyle(tokens.warning)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("agents.card.request")
      if let command = request.command {
        VStack(alignment: .leading, spacing: Spacing.xs) {
          AgentCardScrolling(maxHeight: 220) {
            Text(command)
              .font(.system(size: 11.5, design: .monospaced))
              .lineSpacing(2)
              .foregroundStyle(tokens.fg)
              .accessibilityIdentifier("agents.card.command")
          }
          if request.commandIsCut {
            Label("Cut at 16 KB. The program has the whole request.", systemImage: "scissors")
              .font(.system(size: 11))
              .foregroundStyle(tokens.fgMuted)
              .help(
                "Workroom shows the first 16 KB of a request; the program asks about all of it")
          }
        }
        .padding(Spacing.m)
        .background(
          RoundedRectangle(cornerRadius: Radius.xs, style: .continuous).fill(tokens.surface))
      }
    }
  }
}

// MARK: Working

/// How far through its to-do list it is: "3 of 7", with a bar.
private struct AgentCardProgress: View {
  let progress: AgentCard.Progress
  @Environment(\.themeTokens) private var tokens

  private var words: String { "\(progress.position) of \(progress.count)" }

  var body: some View {
    HStack(spacing: Spacing.m) {
      Text("To-dos")
        .font(.system(size: 11.5))
        .foregroundStyle(tokens.fgMuted)
      GeometryReader { proxy in
        let share = CGFloat(progress.position) / CGFloat(max(progress.count, 1))
        ZStack(alignment: .leading) {
          Capsule().fill(tokens.surface)
          Capsule().fill(tokens.accent).frame(width: proxy.size.width * min(share, 1))
        }
      }
      .frame(height: 4)
      Text(words)
        .font(.system(size: 11.5).monospacedDigit())
        .foregroundStyle(tokens.fgMuted)
        .fixedSize()
    }
    .help("On to-do \(words)")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("To-do \(words)")
    .accessibilityIdentifier("agents.card.progress")
  }
}

/// The subagents its turn runs: a dot, its kind, and its current tool.
private struct AgentCardSubagents: View {
  let subagents: [AgentRow.Subagent]
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      ForEach(subagents) { subagent in
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
          Circle().fill(tokens.accent).frame(width: 5, height: 5)
            .frame(width: 11)
          Text(subagent.type.isEmpty ? "Subagent" : subagent.type)
            .font(.system(size: 11.5))
            .foregroundStyle(tokens.fgMuted)
            .fixedSize()
          Text(subagent.tool ?? "Starting")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(tokens.fgDim)
            .lineLimit(2)
            .truncationMode(.tail)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .accessibilityIdentifier("agents.card.subagents")
  }
}

// MARK: Background work

/// Background shells, or background subagents, each on its own line: its description, how long
/// it has run, and "may have ended" where the daemon no longer follows it.
private struct AgentCardBackground: View {
  let items: [AgentCard.Background]
  let heading: String
  let identifier: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(heading)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tokens.fgDim)
        .accessibilityAddTraits(.isHeader)
      ForEach(items) { item in
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
          Image(systemName: "terminal")
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(tokens.fgDim)
            .frame(width: 11)
          Text(item.description)
            .font(.system(size: 11.5))
            .foregroundStyle(item.isTracked ? tokens.fg : tokens.fgMuted)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: Spacing.s)
          if let note = item.note {
            Text(note)
              .font(.system(size: 11).italic())
              .foregroundStyle(tokens.fgDim)
              .fixedSize()
              .help("Workroom no longer follows it, so it may have stopped")
          }
          AgentTimeLabel(since: item.since, font: .system(size: 11))
        }
        .accessibilityElement(children: .combine)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier(identifier)
  }
}

// MARK: Finished, Failed, Ended

/// The final message, up to 6 lines, then "…".
private struct AgentCardMessage: View {
  let text: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Text(text)
      .font(.system(size: 12))
      .foregroundStyle(tokens.fg)
      // The daemon flattens a message's newlines, so the card cuts it to its lines here too.
      .lineLimit(AgentCardMetrics.textLineLimit)
      .truncationMode(.tail)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityIdentifier("agents.card.message")
  }
}

/// The error in full, in the failure colour.
private struct AgentCardError: View {
  let error: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    AgentCardScrolling(maxHeight: 200) {
      Text(error)
        .font(.system(size: 12))
        .foregroundStyle(tokens.failure)
        .accessibilityIdentifier("agents.card.error")
    }
  }
}

/// Text shown in full, wrapped, that scrolls past `maxHeight`: a long command or error keeps the
/// answers, the place and the peek bar on the card, however tall it is.
private struct AgentCardScrolling<Content: View>: View {
  let maxHeight: CGFloat
  @ViewBuilder let content: Content

  var body: some View {
    ScrollView {
      content
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .scrollIndicators(.automatic)
    .frame(maxHeight: maxHeight)
    .fixedSize(horizontal: false, vertical: true)
  }
}

/// What it changed: the diffstat, and the pull request with its checks and Open PR.
private struct AgentCardChanges: View {
  let changes: AgentChanges
  let open: (AgentChanges.PullRequest) -> Void
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    if !changes.isEmpty {
      HStack(spacing: Spacing.s) {
        if let lines = changes.lines {
          AgentDiffstatChip(insertions: lines.insertions, deletions: lines.deletions)
        }
        if let pullRequest = changes.pullRequest {
          AgentPullRequestChip(pullRequest: pullRequest)
          if let checks = pullRequest.checks { AgentCardChecks(checks: checks) }
          Spacer(minLength: Spacing.s)
          if let url = URL(string: pullRequest.url), !pullRequest.url.isEmpty {
            Button("Open PR") { open(pullRequest) }
              .buttonStyle(AgentActionButtonStyle(kind: .secondary))
              .help(
                "Open pull request #\(pullRequest.number) in your browser: \(url.absoluteString)"
              )
              .accessibilityLabel("Open pull request \(pullRequest.number)")
              .accessibilityIdentifier("agents.card.openPR")
          }
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("agents.card.changes")
    }
  }
}

/// A pull request's checks: passing, failing, running or neutral.
private struct AgentCardChecks: View {
  let checks: CIState
  @Environment(\.themeTokens) private var tokens

  private var words: String {
    switch checks {
    case .passing: "Checks pass"
    case .failing: "Checks fail"
    case .running: "Checks running"
    case .neutral: "Checks done"
    }
  }

  private var glyph: String {
    switch checks {
    case .passing: "checkmark.circle.fill"
    case .failing: "xmark.circle.fill"
    case .running: "circle.dotted"
    case .neutral: "minus.circle"
    }
  }

  private var color: Color {
    switch checks {
    case .passing: tokens.success
    case .failing: tokens.failure
    case .running: tokens.warning
    case .neutral: tokens.fgMuted
    }
  }

  var body: some View {
    Label(words, systemImage: glyph)
      .font(.system(size: 11))
      .foregroundStyle(color)
      .lineLimit(1)
      .fixedSize()
      .help("The pull request's checks: \(words.lowercased())")
      .accessibilityIdentifier("agents.card.checks")
  }
}

/// A quiet line with a glyph: "Resume it from the Agents tab", "Answer it in its terminal".
private struct AgentCardNote: View {
  let text: String
  let systemImage: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Label(text, systemImage: systemImage)
      .font(.system(size: 11.5))
      .foregroundStyle(tokens.fgMuted)
      .fixedSize(horizontal: false, vertical: true)
  }
}

// MARK: Every card

/// The last prompt, up to 6 lines.
private struct AgentCardPrompt: View {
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
        .foregroundStyle(tokens.fgMuted)
        .lineLimit(AgentCardMetrics.textLineLimit)
        .truncationMode(.tail)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Last prompt: \(prompt)")
    .accessibilityIdentifier("agents.card.prompt")
  }
}

/// Where it runs, last: "acme-app / vivid-wheat · Terminal 1 · boxd · no tab open".
private struct AgentCardPlace: View {
  let card: AgentCard
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    card.place.styledLine
      .font(.system(size: 11))
      .foregroundStyle(tokens.fgDim)
      .lineLimit(2)
      .truncationMode(.middle)
      .padding(.top, Spacing.xxs)
      .accessibilityLabel(card.placeLine)
      .accessibilityIdentifier("agents.card.place")
  }
}

// MARK: Screen

/// The screen's last lines, in the terminal's 11 pt monospace, cut at the right edge rather than
/// wrapped; in the peek a screen-height of them, its top cut when the screen has less room.
struct AgentCardScreenView: View {
  let screen: AgentCardScreen
  let isPeek: Bool
  let isStale: Bool
  /// Its terminal has ended: there is no screen, rather than one that can't be read.
  var hasEnded = false
  @Environment(\.themeTokens) private var tokens

  private var identifier: String { isPeek ? "agents.card.peekScreen" : "agents.card.screen" }

  var body: some View {
    switch screen {
    case .none:
      EmptyView()
    case .reading:
      HStack(spacing: Spacing.s) {
        ProgressView().controlSize(.mini)
        Text("Reading the screen…")
          .font(.system(size: 11))
          .foregroundStyle(tokens.fgDim)
      }
      .frame(maxWidth: .infinity, minHeight: isPeek ? 120 : 0, alignment: .center)
      .padding(.vertical, Spacing.s)
      .background(well)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Reading the terminal's screen")
      .accessibilityIdentifier("\(identifier).reading")
    case .unavailable:
      Text(
        hasEnded
          ? "Its terminal has ended, so there's no screen to show."
          : isStale
            ? "Its host isn't connected, so its screen can't be shown."
            : "This terminal's screen can't be shown right now."
      )
      .font(.system(size: 11.5))
      .foregroundStyle(tokens.fgDim)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, minHeight: isPeek ? 120 : 0)
      .padding(Spacing.m)
      .background(well)
      .accessibilityIdentifier("\(identifier).unavailable")
    case .lines(let lines, let notLive):
      VStack(alignment: .leading, spacing: Spacing.xs) {
        if notLive {
          Label("Not live", systemImage: "clock")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tokens.fgMuted)
            .help("The last screen Workroom read before its host's link went down")
            .accessibilityIdentifier("agents.card.notLive")
        }
        // The element is the text's own string, which is what a test sees, as in the panel's
        // preview; a fresh one for each read.
        Text(lines.joined(separator: "\n"))
          .font(AgentCardMetrics.screenFont)
          .lineSpacing(AgentCardMetrics.screenLineSpacing)
          .foregroundStyle(notLive ? tokens.fgMuted : tokens.fg)
          // Its own width and height: lines longer than the card are cut at its edge, as a
          // terminal narrower than its text cuts them, never wrapped or scaled.
          .fixedSize()
          .id(lines)
          // The zero minimum keeps the well at the card's width: without it the frame grows to
          // the longest line's.
          .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
          // In the peek, no taller than the room the screen leaves: its top goes first.
          .frame(minHeight: 0, maxHeight: isPeek ? .infinity : nil, alignment: .bottomLeading)
          .clipped()
          .padding(.horizontal, Spacing.m)
          .padding(.vertical, Spacing.s)
          .background(well)
          .accessibilityIdentifier(identifier)
      }
      .layoutPriority(-1)
    }
  }

  private var well: some View {
    RoundedRectangle(cornerRadius: Radius.s, style: .continuous).fill(tokens.surface)
  }
}

// MARK: The peek bar

/// The bar at the foot of every card: "More of the screen", with ⌥ and Space as hints, switches
/// the peek; in the peek, "Less of the screen" switches it back.
private struct AgentCardPeekBar: View {
  let isPeek: Bool
  let action: () -> Void
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  private var title: String { isPeek ? "Less of the screen" : "More of the screen" }

  var body: some View {
    Button(action: action) {
      HStack(spacing: Spacing.s) {
        Image(systemName: isPeek ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
          .font(.system(size: 10.5, weight: .medium))
        Text(title)
          .font(.system(size: 11.5))
        Spacer(minLength: Spacing.s)
        AgentCardKeyHint(text: "⌥")
        Text("or")
          .font(.system(size: 10.5))
          .foregroundStyle(tokens.fgDim)
        AgentCardKeyHint(text: "Space")
      }
      .foregroundStyle(hovered ? tokens.fg : tokens.fgMuted)
      .padding(.horizontal, AgentCardMetrics.padding)
      .frame(height: 30)
      .frame(maxWidth: .infinity)
      .background(hovered ? tokens.hover : Color.clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(
      isPeek
        ? "Back to the card (let go of ⌥, or press Space in the Agents view)"
        : "Show the screen as it is now (hold ⌥, or press Space in the Agents view)"
    )
    .accessibilityLabel(title)
    .accessibilityIdentifier("agents.card.peekBar")
  }
}

/// A key's name in a small keycap.
private struct AgentCardKeyHint: View {
  let text: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Text(text)
      .font(.system(size: 10, weight: .medium))
      .foregroundStyle(tokens.fgMuted)
      .padding(.horizontal, 5)
      .frame(minWidth: 18, minHeight: 16)
      .background(
        RoundedRectangle(cornerRadius: Radius.xs - 1, style: .continuous)
          .strokeBorder(tokens.border, lineWidth: 1)
      )
      .accessibilityHidden(true)
  }
}
