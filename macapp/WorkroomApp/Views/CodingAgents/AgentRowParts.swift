import DesignSystem
import SwiftUI
import WorkroomDomain

// The parts every Agents row is drawn from (#761, #763), the Agents tab's and the sidebar's Agents
// view's alike: the status mark, the program tile, the right-now line, the meta column's subagent
// dots and change chips, and the time in state. Each reads only what it draws: the time label and
// a row's spoken label are the only views that read the ticker, and the change chips the only ones
// that read the workroom's VCS status, so a tick or a status sweep re-runs them and no row.

// MARK: Status mark

/// A row's status mark (`AgentStatusGroup`): the raised hand while it needs you, the failure and
/// finished marks the tabs and sidebar draw, a turning arc while it works, a ring when idle and a
/// dashed ring once ended. A host whose link is down adds a clock badge: what it shows may be out
/// of date. The glyph sits centred in a square `size` wide, so it lines up with whatever shares its
/// row's first line.
struct AgentStatusMark: View {
  let group: AgentStatusGroup
  var stale = false
  /// The square it is drawn in: 18 on the Agents tab's rows, 14 on the sidebar's, 12 in counts.
  var size: CGFloat = 14
  /// Drawn in this colour instead of its status's: on a row selected in the accent colour, where
  /// the working mark's accent would vanish.
  var tint: Color?
  @Environment(\.themeTokens) private var tokens
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// The mark's colour in `tokens`.
  static func color(_ group: AgentStatusGroup, in tokens: ThemeTokens) -> Color {
    switch group {
    case .needsYou: tokens.warning
    case .failed: tokens.failure
    case .working: tokens.accent
    case .finished: tokens.success
    case .idle: tokens.fgMuted
    case .ended: tokens.fgDim
    }
  }

  /// The share of its square an SF Symbol's circle fills at this font size: a 16 pt
  /// `checkmark.circle.fill` is 16.4 pt across, and the prototype's circles are 14 of 16.
  private var glyphFont: Font { .system(size: (size * 0.84).rounded(), weight: .regular) }

  /// One unit of the prototype's 16-unit mark box.
  private var unit: CGFloat { size / 16 }

  var body: some View {
    let color = tint ?? Self.color(group, in: tokens)
    glyph(color)
      .frame(width: size, height: size)
      .mask { if stale { staleCutout } else { Rectangle() } }
      .overlay(alignment: .bottomTrailing) {
        if stale { staleBadge }
      }
      .accessibilityHidden(true)
  }

  private var badgeSide: CGFloat { (size * 0.6).rounded() }

  /// The badge's place cut out of the glyph, a point wider than the badge: whatever the row is
  /// drawn on (a tint, the selection, the hover wash) shows through the gap, as no fill could.
  private var staleCutout: some View {
    Rectangle()
      .overlay(alignment: .bottomTrailing) {
        Circle()
          .frame(width: badgeSide + 2, height: badgeSide + 2)
          .offset(x: badgeSide / 2, y: badgeSide / 2 - 0.5)
          .blendMode(.destinationOut)
      }
      .compositingGroup()
  }

  @ViewBuilder private func glyph(_ color: Color) -> some View {
    switch group {
    case .needsYou:
      Image(systemName: "hand.raised.fill").font(glyphFont).foregroundStyle(color)
    case .failed:
      Image(systemName: "exclamationmark.circle.fill").font(glyphFont).foregroundStyle(color)
    case .finished:
      Image(systemName: "checkmark.circle.fill").font(glyphFont).foregroundStyle(color)
    // Drawn to the prototype's 16-unit box (`unit`): the arc's ring is 12 across with a 2 stroke,
    // the idle ring 11 with 1.6, the ended ring 11 with 1.4 dashed 2 on, 2.3 off.
    case .working:
      AgentWorkingArc(color: color, lineWidth: unit * 2, still: reduceMotion)
        .padding(unit * 2)
    case .idle:
      Circle().strokeBorder(color, lineWidth: unit * 1.6)
        .padding(unit * 1.7)
    case .ended:
      Circle()
        .strokeBorder(
          color, style: StrokeStyle(lineWidth: unit * 1.4, dash: [unit * 2, unit * 2.3])
        )
        .padding(unit * 1.8)
    }
  }

  /// The clock badge, over the gap `staleCutout` leaves in the glyph.
  private var staleBadge: some View {
    let side = badgeSide
    return Image(systemName: "clock.fill")
      .font(.system(size: side - 1, weight: .semibold))
      .foregroundStyle(tokens.fgMuted)
      .frame(width: side, height: side)
      .offset(x: side / 2 - 1, y: side / 2 - 1.5)
  }
}

/// The working mark: a quarter arc turning once a second over its faint ring. Every arc on screen
/// is drawn at the same angle, from the clock, so a column of them turns together. Still, as a
/// quarter arc, with Reduce Motion.
struct AgentWorkingArc: View {
  let color: Color
  let lineWidth: CGFloat
  var still = false

  var body: some View {
    if still {
      arc(angle: .zero)
    } else {
      TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
        let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
        arc(angle: .degrees(turn * 360))
      }
    }
  }

  private func arc(angle: Angle) -> some View {
    ZStack {
      Circle().stroke(color.opacity(0.22), lineWidth: lineWidth)
      Circle().trim(from: 0, to: 0.25)
        .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        .rotationEffect(angle - .degrees(90))
    }
  }
}

// MARK: Program tile

/// The program a row's coding agent is, as a small tile before its title: Claude Code's asterisk
/// on its terracotta, Codex's "cx" in black and white (inverted with the appearance, as its own
/// mark is), and any other program's first two letters on a raised tile.
struct AgentProgramTile: View {
  let program: AgentProgram
  var size: CGFloat = 18
  @Environment(\.themeTokens) private var tokens

  /// Claude Code's brand colour, the same in every theme.
  static let claude = Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255)

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size * 5 / 18, style: .continuous)
    tile(shape)
      .frame(width: size, height: size)
      .help(program.name)
      .accessibilityHidden(true)
  }

  @ViewBuilder private func tile(_ shape: RoundedRectangle) -> some View {
    switch program {
    case .agent(.claude):
      AgentClaudeAsterisk()
        .stroke(.white, style: StrokeStyle(lineWidth: size * 2.1 / 16 * 11 / 18, lineCap: .round))
        .frame(width: size * 11 / 18, height: size * 11 / 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(shape.fill(Self.claude))
    case .agent(.codex):
      lettered("cx", shape)
    case .agent(.pi):
      lettered("π", shape)
    case .agent(.omp):
      lettered("om", shape)
    case .other(let name):
      Text(String(name.isEmpty ? "?" : name.prefix(2)).lowercased())
        .font(.system(size: size * 9.5 / 18, weight: .bold, design: .monospaced))
        .foregroundStyle(tokens.fgMuted)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(shape.fill(tokens.surface))
        .overlay(shape.strokeBorder(tokens.border, lineWidth: 1))
    }
  }
}

extension AgentProgramTile {
  /// A known agent with no mark of its own drawn here: its letters on the inverse of the theme.
  private func lettered(_ letters: String, _ shape: RoundedRectangle) -> some View {
    let dark = tokens.colorScheme == .dark
    return Text(letters)
      .font(.system(size: size * 9.5 / 18, weight: .bold, design: .monospaced))
      .foregroundStyle(dark ? Color(white: 0.07) : .white)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(shape.fill(dark ? Color(white: 0.914) : Color(white: 0.106)))
  }
}

/// Claude Code's asterisk as three strokes through the centre, in a 16 × 16 box.
struct AgentClaudeAsterisk: Shape {
  func path(in rect: CGRect) -> Path {
    let scale = min(rect.width, rect.height) / 16
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: rect.minX + x * scale, y: rect.minY + y * scale)
    }
    var path = Path()
    path.move(to: point(8, 1.6))
    path.addLine(to: point(8, 14.4))
    path.move(to: point(2.45, 4.8))
    path.addLine(to: point(13.55, 11.2))
    path.move(to: point(2.45, 11.2))
    path.addLine(to: point(13.55, 4.8))
    return path
  }
}

// MARK: Right-now line

/// What a row's coding agent is doing right now, on one line after a small glyph: the request it
/// waits on in the waiting colour, its error in the failure colour, its last message once
/// finished, and the tool it runs in monospace.
struct AgentRightNowLine: View {
  let rightNow: AgentRow.RightNow
  /// The sidebar's smaller line.
  var compact = false
  @Environment(\.themeTokens) private var tokens

  private var isTool: Bool { rightNow.tone == .tool }

  private var font: Font {
    switch (compact, isTool) {
    case (false, false): .system(size: 12)
    case (false, true): .system(size: 11.5, design: .monospaced)
    case (true, false): .system(size: 11.5)
    case (true, true): .system(size: 10.5, design: .monospaced)
    }
  }

  private var textColor: Color {
    switch rightNow.tone {
    case .waiting: tokens.warning
    case .failed: tokens.failure
    case .finished: tokens.fg
    case .tool, .ended: rightNow.isLast ? tokens.fgDim : tokens.fgMuted
    }
  }

  var body: some View {
    HStack(spacing: compact ? 5 : Spacing.s) {
      glyph
        .frame(width: compact ? 10 : 11, height: compact ? 10 : 11)
        .foregroundStyle(tokens.fgDim)
      Text(rightNow.text)
        .font(font)
        .foregroundStyle(textColor)
        .lineLimit(1)
        .truncationMode(.tail)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(rightNow.spoken)
  }

  @ViewBuilder private var glyph: some View {
    let size: CGFloat = compact ? 9 : 10
    switch rightNow.tone {
    case .waiting: Image(systemName: "hand.raised.fill").font(.system(size: size))
    case .failed: Image(systemName: "exclamationmark.circle.fill").font(.system(size: size))
    case .finished: Image(systemName: "checkmark.circle.fill").font(.system(size: size))
    // The prototype's dot: 5.2 of a 16 pt box.
    case .tool: Circle().frame(width: size * 0.36, height: size * 0.36)
    case .ended: Image(systemName: "text.alignleft").font(.system(size: size - 1))
    }
  }
}

/// The background shells a row's stopped turn left running, on one line under its right-now line
/// (an Idle row has none, so it takes that line's place), in the right-now line's columns: a
/// terminal glyph, then "2 shells running: npm run dev, …".
struct AgentBackgroundShellsLine: View {
  let text: String
  /// The sidebar's smaller line.
  var compact = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: compact ? 5 : Spacing.s) {
      Image(systemName: "terminal")
        .font(.system(size: compact ? 8 : 9, weight: .medium))
        .frame(width: compact ? 10 : 11, height: compact ? 10 : 11)
        .foregroundStyle(tokens.fgDim)
      Text(text)
        .font(.system(size: compact ? 10.5 : 11.5))
        .foregroundStyle(tokens.fgDim)
        .lineLimit(1)
        .truncationMode(.tail)
    }
    // No `.help` of its own: the row's tooltip, which names the shells too, covers it.
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(text)
  }
}

// MARK: Meta

/// A row's running subagents: a dot each, up to three, and how many.
struct AgentSubagentDots: View {
  let count: Int
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: 3) {
      ForEach(0..<min(count, 3), id: \.self) { _ in
        Circle().fill(tokens.accent).frame(width: 6, height: 6)
      }
      Text(count == 1 ? "1 subagent" : "\(count) subagents")
        .font(.system(size: 11))
        .foregroundStyle(tokens.fgDim)
        .padding(.leading, 1)
    }
    .fixedSize()
    .help(count == 1 ? "Running 1 subagent" : "Running \(count) subagents")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(count == 1 ? "1 subagent" : "\(count) subagents")
  }
}

/// A small chip in a row's meta column: 18 pt tall on the hover wash.
private struct AgentMetaChip<Content: View>: View {
  @ViewBuilder let content: Content
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: Spacing.xs) { content }
      .font(.system(size: 11).monospacedDigit())
      .padding(.horizontal, Spacing.s)
      .frame(height: 18)
      .background(RoundedRectangle(cornerRadius: Radius.xs, style: .continuous).fill(tokens.hover))
      .fixedSize()
  }
}

/// The uncommitted lines of a row's workroom: "+64 −12".
struct AgentDiffstatChip: View {
  let insertions: Int
  let deletions: Int
  @Environment(\.themeTokens) private var tokens

  static func words(_ insertions: Int, _ deletions: Int) -> String {
    func lines(_ count: Int) -> String { count == 1 ? "1 line" : "\(count) lines" }
    return "\(lines(insertions)) added and \(lines(deletions)) removed, not yet committed"
  }

  var body: some View {
    AgentMetaChip {
      Text("+\(insertions)").foregroundStyle(tokens.diffAddFg)
      Text("−\(deletions)").foregroundStyle(tokens.diffRemoveFg)
    }
    .help("In this workroom: \(Self.words(insertions, deletions))")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Self.words(insertions, deletions))
  }
}

/// The pull request of a row's workroom's branch: "#42", green while open.
struct AgentPullRequestChip: View {
  let pullRequest: AgentChanges.PullRequest
  @Environment(\.themeTokens) private var tokens

  private var state: String {
    if pullRequest.isDraft, pullRequest.state == .open { return "draft" }
    return pullRequest.state.rawValue
  }

  private var color: Color {
    switch pullRequest.state {
    case .open: pullRequest.isDraft ? tokens.fgMuted : tokens.success
    case .merged: tokens.accent
    case .closed: tokens.fgMuted
    }
  }

  var body: some View {
    AgentMetaChip {
      Image(systemName: "arrow.triangle.pull").font(.system(size: 9, weight: .semibold))
      Text("#\(pullRequest.number)")
    }
    .foregroundStyle(color)
    .help("Pull request #\(pullRequest.number), \(state): \(pullRequest.title)")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("pull request \(pullRequest.number), \(state)")
  }
}

/// A row's change chips, read from its workroom's VCS status (`AgentChanges`). A leaf of its own,
/// so a status sweep re-runs it and not its row. Nothing for a terminal in no workroom, or one
/// whose status has nothing to show.
struct AgentChangesChips: View {
  let workroomRow: SidebarID?
  var status: VCSStatusService = .shared

  var body: some View {
    let changes = AgentChanges(workroomRow.flatMap { status.workroomStatuses[$0] })
    if let lines = changes.lines {
      AgentDiffstatChip(insertions: lines.insertions, deletions: lines.deletions)
    }
    if let pullRequest = changes.pullRequest {
      AgentPullRequestChip(pullRequest: pullRequest)
    }
  }
}

// MARK: Time in state

/// How long a row has been in its state, "6s", "6m", "1h 4m", counted by the app's one ticker
/// (`AgentsTicker`), which only this label reads. Empty when not known.
struct AgentTimeLabel: View {
  let since: Date?
  var font: Font = .system(size: 11.5)
  /// Drawn in this colour instead of the dim one: on a row selected in the accent colour.
  var color: Color?
  var ticker: AgentsTicker = .shared
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    if let since {
      let now = ticker.now
      Text(AgentDuration.short(from: since, to: now))
        .font(font.monospacedDigit())
        .foregroundStyle(color ?? tokens.fgDim)
        .lineLimit(1)
        .fixedSize()
        .help("In this state for \(AgentDuration.spoken(from: since, to: now))")
        .accessibilityHidden(true)
    }
  }
}

/// A row's spoken label (`AgentRow.accessibilityLabel`), which says how long it has been in its
/// state: the modifier reads the ticker, so a tick re-runs it and not the row it labels.
struct AgentRowAccessibility: ViewModifier {
  let row: AgentRow
  var ticker: AgentsTicker = .shared

  func body(content: Content) -> some View {
    content.accessibilityLabel(row.accessibilityLabel(now: ticker.now))
  }
}

extension View {
  /// The row's spoken label, with its time in state as of the ticker's last tick.
  func agentRowAccessibility(_ row: AgentRow) -> some View {
    modifier(AgentRowAccessibility(row: row))
  }
}

// MARK: Place

extension AgentPlace {
  /// The row's place line as text: "acme-app / vivid-wheat · Terminal 1 · ☁ boxd · no tab open",
  /// the host after a cloud and "no tab open" in italics.
  var styledLine: Text {
    var text = Text(workroomPath.map { "\($0) · \(terminal)" } ?? terminal)
    if let host {
      text = text + Text(" · ") + Text(Image(systemName: "cloud")) + Text(" \(host)")
    }
    if !hasTab { text = text + Text(" · ") + Text(AgentRow.noTabOpen).italic() }
    return text
  }
}
