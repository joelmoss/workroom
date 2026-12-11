import AppKit
import DesignSystem
import SwiftUI

/// The Agents panel (#764), the prototype's variant C: the filter field with the status counts,
/// the coding agents grouped by status on the left (the chosen one in the accent colour), and on
/// the right a live preview of the chosen one's screen with its answers and Go to Terminal; the
/// keys along the bottom. The filter keeps the keyboard throughout (`AgentsPanelModel.handle`).
struct AgentsPanelView: View {
  @Bindable var model: AgentsPanelModel
  let controller: AgentsPanelController
  @FocusState private var filterFocused: Bool
  @State private var presented = false
  @Environment(\.themeTokens) private var tokens
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let cornerRadius: CGFloat = 14

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    VStack(spacing: 0) {
      AgentsPanelQuery(
        filter: $model.filter, counts: model.list.counts, focused: $filterFocused, onKey: handle)
      Hairline()
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      Hairline()
      AgentsPanelKeyHints()
    }
    .background {
      ZStack {
        RailGlassBackground(cornerRadius: Self.cornerRadius)
        // The theme's own colour over the glass, so the panel reads as Workroom's; opaque with
        // Reduce Transparency.
        tokens.bg.opacity(reduceTransparency ? 1 : 0.72)
      }
    }
    .clipShape(shape)
    .overlay(shape.strokeBorder(tokens.border, lineWidth: 1))
    .background { shadowCaster(shape) }
    // The window fades in (`AgentsPanelController.show`); the slab grows into place as it does.
    .scaleEffect(presented || reduceMotion ? 1 : 0.97)
    .padding(SwitcherRailLayout.shadowMargin)
    .onAppear(perform: present)
    .onChange(of: model.openings) { present() }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Agents")
    .accessibilityIdentifier("agents.panel.content")
  }

  @ViewBuilder private var content: some View {
    if model.list.rows.isEmpty {
      MessageState(
        "No coding agents running", systemImage: AgentsIcon.systemImage,
        detail:
          "Start Claude Code or Codex in any terminal and it shows here: what it's doing, and "
          + "anything it needs from you."
      )
      .frame(maxWidth: 420)
      .accessibilityIdentifier("agents.panel.empty")
    } else if model.list.sections.isEmpty {
      MessageState(
        "No coding agents match “\(model.filter)”", systemImage: "magnifyingglass",
        detail: "The filter looks in titles, projects, workrooms, terminals, programs and prompts."
      )
      .frame(maxWidth: 420)
      .accessibilityIdentifier("agents.panel.noMatches")
    } else {
      GeometryReader { geometry in
        HStack(spacing: 0) {
          rowsList
            .frame(width: (geometry.size.width / 2.15).rounded())
          VerticalHairline()
          if let row = model.selectedRow {
            AgentsPanelPreviewPane(
              row: row, screen: model.preview.screen,
              showsRequestDetail: $model.showsRequestDetail,
              answer: { model.send($0, to: row.id) },
              open: { controller.choose(row.id) },
              backToFilter: { filterFocused = true }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
          } else {
            Color.clear
          }
        }
      }
    }
  }

  private var rowsList: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(model.list.sections) { section in
            AgentsPanelHeading(title: section.title)
            ForEach(section.rows) { row in
              AgentsPanelRow(
                row: row, isSelected: model.selected == row.id,
                select: {
                  model.select(row.id)
                  filterFocused = true
                },
                open: { controller.choose(row.id) }
              )
              // A fresh row as it moves to another status's section: one carried across kept
              // drawing its old state (the hand and "Asks…" under Working once answered).
              .id("\(row.id.uuidString).\(row.group)")
              .id(row.id)
            }
          }
        }
        .padding(6)
      }
      .scrollIndicators(.automatic)
      .onHover { model.list.isPointerInside = $0 }
      .onChange(of: model.selected) { _, id in
        guard let id else { return }
        proxy.scrollTo(id)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Coding agents")
    .accessibilityIdentifier("agents.panel.list")
  }

  /// The panel came up: it pops in, and its filter takes the keys once its window is key.
  private func present() {
    presented = false
    withAnimation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82)) {
      presented = true
    }
    DispatchQueue.main.async { filterFocused = true }
  }

  private func handle(_ key: AgentsKeyboard.Key) -> Bool {
    let before = model.selected
    switch model.handle(key) {
    case .handled:
      if model.selected != before, let row = model.selectedRow {
        // The filter keeps VoiceOver's focus, so it hears which row it chose.
        AccessibilityNotification.Announcement(row.accessibilityLabel(now: Date())).post()
      }
      return true
    case .pass:
      return false
    case .close:
      controller.close(.dismissed)
      return true
    case .open(let id):
      controller.choose(id)
      return true
    }
  }

  /// The slab's drop shadow, as the switcher rail casts its own (`SwitcherRailView`): the shape's
  /// shadow with the shape punched out, so nothing opaque sits under the glass.
  private func shadowCaster(_ shape: RoundedRectangle) -> some View {
    shape
      .fill(Color.black)
      .shadow(color: .black.opacity(0.34), radius: 16, y: 8)
      .compositingGroup()
      .mask {
        Rectangle()
          .padding(-SwitcherRailLayout.shadowMargin)
          .overlay { shape.blendMode(.destinationOut) }
          .compositingGroup()
      }
  }
}

/// A 1 px vertical rule in the theme's border colour.
private struct VerticalHairline: View {
  @Environment(\.themeTokens) private var tokens
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    Rectangle().fill(tokens.border).frame(width: 1 / displayScale)
  }
}

// MARK: - Filter

/// The panel's top line: the magnifier, the filter field and how many agents are in each status.
private struct AgentsPanelQuery: View {
  @Binding var filter: String
  let counts: [AgentStatusGroup: Int]
  var focused: FocusState<Bool>.Binding
  let onKey: (AgentsKeyboard.Key) -> Bool
  @Environment(\.themeTokens) private var tokens

  private static let shown: [AgentStatusGroup] = [.needsYou, .working, .finished, .failed]

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(tokens.fgDim)
        .accessibilityHidden(true)
      TextField("Filter coding agents", text: $filter)
        .textFieldStyle(.plain)
        .font(.system(size: 16))
        .foregroundStyle(tokens.fg)
        .focused(focused)
        .onKeyPress(phases: .down) { press in
          guard let key = AgentsTabKeys.key(press) else { return .ignored }
          return onKey(key) ? .handled : .ignored
        }
        .help(
          "Filter by title, project, workroom, terminal, program, message or prompt. ↑↓ choose a "
            + "coding agent, Return goes to its terminal."
        )
        .accessibilityLabel("Filter coding agents")
        .accessibilityHint(
          "Up and down arrows choose a coding agent, Return goes to its terminal, Escape closes"
        )
        .accessibilityIdentifier("agents.panel.filter")
      HStack(spacing: Spacing.l) {
        ForEach(Self.shown.filter { (counts[$0] ?? 0) > 0 }, id: \.self) { group in
          let count = counts[group] ?? 0
          HStack(spacing: 4) {
            AgentStatusMark(group: group, size: 12)
            Text("\(count)")
              .font(.system(size: 11.5).monospacedDigit())
              .foregroundStyle(tokens.fgMuted)
          }
          .fixedSize()
          .help(AgentsTabCounts.words(group, count))
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(AgentsTabCounts.words(group, count))
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("agents.panel.counts")
    }
    .padding(.horizontal, 14)
    .frame(height: 46)
  }
}

// MARK: - List

/// A status group's heading: its name in small capitals.
private struct AgentsPanelHeading: View {
  let title: String
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Text(title.uppercased())
      .font(.system(size: 10.5, weight: .semibold))
      .kerning(0.5)
      .foregroundStyle(tokens.fgDim)
      .padding(.horizontal, 8)
      .padding(.top, 8)
      .padding(.bottom, 3)
      .accessibilityAddTraits(.isHeader)
  }
}

/// One coding agent in the panel's list: its mark, title and time in state, and under them where
/// it is and what it's doing. A click chooses it, a double-click goes to its terminal.
private struct AgentsPanelRow: View {
  let row: AgentRow
  let isSelected: Bool
  let select: () -> Void
  let open: () -> Void
  @State private var hovered = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let onAccent = isSelected ? tokens.accentForeground : nil
    Button(action: select) {
      HStack(alignment: .top, spacing: 9) {
        AgentStatusMark(group: row.group, stale: row.isStale, size: 14, tint: onAccent)
          .frame(width: 16, height: 17)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 9) {
            Text(row.title.text)
              .font(.system(size: 12.5, weight: .medium))
              .foregroundStyle(
                onAccent ?? (row.title.isWeak ? tokens.fgMuted : tokens.fg)
              )
              .lineLimit(1)
              .truncationMode(.tail)
            Spacer(minLength: 4)
            AgentTimeLabel(
              since: row.since, font: .system(size: 11),
              color: onAccent.map { $0.opacity(0.75) })
          }
          .frame(height: 17)
          Text(secondLine)
            .font(.system(size: 11))
            .foregroundStyle(onAccent.map { $0.opacity(0.75) } ?? tokens.fgDim)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      .padding(.vertical, 6)
      .padding(.horizontal, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(isSelected ? tokens.accent : hovered ? tokens.hover : .clear)
      )
      .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
    .buttonStyle(.plain)
    .simultaneousGesture(TapGesture(count: 2).onEnded(open))
    .onHover { hovered = $0 }
    .help(row.tooltip)
    .accessibilityElement(children: .ignore)
    .agentRowAccessibility(row)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    .accessibilityHint("Chooses it. Double-click goes to its terminal.")
    .accessibilityAction(named: "Go to Terminal", open)
    .accessibilityIdentifier("agents.panel.row.\(row.id.uuidString)")
  }

  /// "acme-app / vivid-wheat · Wants to Bash: npm test"; an Idle row names its background shells,
  /// or only where it is.
  private var secondLine: String {
    let place = row.place.workroomPath ?? row.place.terminal
    guard let now = row.rightNow?.text ?? row.backgroundShells else { return place }
    return "\(place) · \(now)"
  }
}

// MARK: - Preview

/// The chosen coding agent: its header (mark, program, title), where it is, what it's doing right
/// now, its screen live, and its answers and Go to Terminal.
private struct AgentsPanelPreviewPane: View {
  let row: AgentRow
  let screen: AgentsPanelPreview.Screen
  /// The request's whole text is up in its popover (`AgentsPanelModel.showsRequestDetail`).
  @Binding var showsRequestDetail: Bool
  let answer: (AgentAnswer) -> Void
  let open: () -> Void
  /// Escape in the reply field: the filter takes the keys back.
  let backToFilter: () -> Void
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(spacing: 0) {
      header
      Hairline()
      AgentsPanelScreen(screen: screen, isStale: row.isStale)
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
      Hairline()
      // An ended agent's terminal is back at its shell, which would run a reply as a command.
      if row.group != .ended {
        AgentReplyField(
          sessionID: row.id, programName: row.program.name, isHeld: row.request != nil,
          identifierPrefix: "agents.panel", onEscape: backToFilter
        )
        // One field per session: a reply half-typed for one agent never follows the selection.
        .id(row.id)
        .padding(.horizontal, 16)
        .padding(.top, 10)
      }
      actions
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("agents.panel.preview")
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: Spacing.m) {
        AgentStatusMark(group: row.group, stale: row.isStale, size: 18)
        AgentProgramTile(program: row.program, size: 18)
        Text(row.title.text)
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(row.title.isWeak ? tokens.fgMuted : tokens.fg)
          .lineLimit(1)
          .truncationMode(.tail)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("agents.panel.preview.title")
        Spacer(minLength: Spacing.m)
        AgentTimeLabel(since: row.since)
      }
      .help(row.tooltip)
      HStack(spacing: Spacing.s) {
        row.place.styledLine
          .font(.system(size: 11.5))
          .foregroundStyle(tokens.fgDim)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(row.place.tooltipLine)
        if !row.subagents.isEmpty { AgentSubagentDots(count: row.subagents.count) }
        AgentChangesChips(
          workroomRow: AgentsDirectory.shared.session(row.id).flatMap(AgentChanges.workroomRow(of:))
        )
      }
      if let rightNow = row.rightNow {
        HStack(spacing: Spacing.s) {
          AgentRightNowLine(rightNow: rightNow)
            .help(row.tooltip)
            .accessibilityIdentifier("agents.panel.preview.rightNow")
          if let request = row.request {
            AgentRequestDetailButton(
              request: request, identifierPrefix: "agents.panel", isShowing: $showsRequestDetail)
          }
        }
      }
      if let shells = row.backgroundShells {
        AgentBackgroundShellsLine(text: shells)
          .help(row.tooltip)
          .accessibilityIdentifier("agents.panel.preview.backgroundShells")
      }
    }
    .padding(.top, 14)
    .padding(.horizontal, 16)
    .padding(.bottom, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var actions: some View {
    HStack(spacing: Spacing.s) {
      AgentAnswerButtons(
        answers: row.answers, programName: row.program.name, identifierPrefix: "agents.panel",
        answer: answer)
      Spacer(minLength: Spacing.m)
      Button(action: open) {
        HStack(spacing: Spacing.s) {
          Text("Go to Terminal")
          Text("↩")
            .font(.system(size: 10.5))
            .opacity(0.6)
            .accessibilityHidden(true)
        }
      }
      .buttonStyle(AgentActionButtonStyle(kind: row.answers.isEmpty ? .primary : .secondary))
      .help("Go to \(row.place.terminal)\(row.place.workroom.map { " in \($0)" } ?? "") (↩)")
      .accessibilityHint("Or press Return")
      .accessibilityIdentifier("agents.panel.goToTerminal")
    }
    .padding(.vertical, 10)
    .padding(.horizontal, 16)
  }
}

/// The chosen session's screen, read about once a second: its last lines at the bottom, fading out
/// towards the top, as the prototype's live screen does.
private struct AgentsPanelScreen: View {
  let screen: AgentsPanelPreview.Screen
  let isStale: Bool
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    switch screen {
    case .loading:
      ProgressView()
        .controlSize(.small)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("Reading the terminal's screen")
        .accessibilityIdentifier("agents.panel.screen.loading")
    case .unavailable:
      Text(
        isStale
          ? "Its host isn't connected, so its screen can't be shown."
          : "This terminal's screen can't be shown right now."
      )
      .font(.system(size: 12))
      .foregroundStyle(tokens.fgDim)
      .multilineTextAlignment(.center)
      .padding(Spacing.xl)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityIdentifier("agents.panel.screen.unavailable")
    case .text(let text):
      // The element is the text's own string, which is what VoiceOver reads and a test sees: an
      // `.accessibilityValue` on a container reads back empty. A fresh element for each read: a
      // `Text` whose string changes can keep its first accessibility value (macOS 27).
      Text(text)
        .font(.system(size: 11, design: .monospaced))
        .lineSpacing(3.5)
        .foregroundStyle(tokens.fg)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Its whole height, so the frame below clips its top rather than truncating its end.
        .fixedSize(horizontal: false, vertical: true)
        .id(text)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        // No taller than the room it has, however tall the screen: without the zero minimum the
        // frame grows to the text's whole height and pushes the reply field and the answers out
        // of the panel.
        .frame(
          maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .bottomLeading
        )
        .clipped()
        // Clicks only where it shows: clipping doesn't trim hit-testing, and the text's top, cut
        // off above, would otherwise sit over the header and take the request detail button's
        // clicks.
        .contentShape(Rectangle())
        .mask {
          LinearGradient(
            stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18)],
            startPoint: .top, endPoint: .bottom)
        }
        .help("The terminal's screen, read about once a second")
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agents.panel.screen")
    }
  }
}

// MARK: - Key hints

/// The keys along the bottom, and the panel's own shortcut at the trailing edge.
private struct AgentsPanelKeyHints: View {
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: Spacing.xl) {
      hint(["↑", "↓"], "choose")
      hint(["↩"], "go to terminal")
      hint(["1", "2", "3"], "answer")
      hint(["esc"], "close")
      Spacer(minLength: Spacing.l)
      if let label = Shortcuts.shared.table.label(for: .agentsPanel) {
        Text("\(label) from any app")
          .help("Change it in Settings ▸ Shortcuts")
      }
    }
    .font(.system(size: 11))
    .foregroundStyle(tokens.fgDim)
    .padding(.horizontal, 14)
    .frame(height: 30)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      "Up and down arrows choose, Return goes to the terminal, 1, 2 and 3 answer, Escape closes"
    )
    .accessibilityIdentifier("agents.panel.hints")
  }

  private func hint(_ keys: [String], _ what: String) -> some View {
    HStack(spacing: 4) {
      ForEach(keys, id: \.self) { key in
        Text(key)
          .font(.system(size: 10.5))
          .foregroundStyle(tokens.fgMuted)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(tokens.hover))
      }
      Text(what)
    }
    .fixedSize()
  }
}
