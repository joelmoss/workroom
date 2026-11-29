import DesignSystem
import SwiftUI

/// A pane's request banner (#771): while its session's coding agent waits on a request the daemon
/// holds, the pane shows what it asks and its answers, in the failed-command diagnosis banner's
/// style (`TerminalCodingAgentBanner`). It floats over the top of the terminal, so the program's
/// own prompt at the bottom stays in view and the terminal keeps its size. Answering it here, or
/// anywhere else, or in the terminal, removes it when the status event that ends the hold arrives.
///
/// Its own view, reading the directory and the Labs switch itself, so only it re-runs as sessions
/// change, never the pane around the terminal.
struct AgentPaneRequestBanner: View {
  let sessionID: UUID?
  var lab: AgentsLab = .shared
  var directory: AgentsDirectory = .shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let session = sessionID.flatMap { lab.isOn ? directory.observedSession($0) : nil }
    let request = AgentPaneBanner.request(for: session, labOn: lab.isOn)
    ZStack {
      if let session, let request {
        AgentPaneRequestCard(request: request) { answer in
          AgentAnswerers.shared.answer(answer, for: session)
        }
        .id(request.heldID)
        .transition(
          reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
      }
    }
    .animation(
      reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.86),
      value: request?.heldID)
  }
}

/// The banner in its pane, clear of the scrollback find bar (⌘F) while that's open over the same
/// pane: the bar sits at the top trailing corner, and in a narrow pane or a split it would cover the
/// banner's headline.
struct AgentPaneRequestBannerSlot: View {
  let sessionID: UUID?
  @ObservedObject var search: TerminalSearchModel
  /// The find bar shows only over the focused pane.
  let showsFind: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// Below the find bar: its 26 pt bar and 10 pt inset (`TerminalSearchBar`), less the card's own
  /// 8 pt, and a 6 pt gap.
  static let findClearance: CGFloat = 34

  var body: some View {
    let clear = showsFind && search.isActive
    AgentPaneRequestBanner(sessionID: sessionID)
      .padding(.top, clear ? Self.findClearance : 0)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: clear)
  }
}

/// The banner itself: the request on one line, its full text behind a disclosure, and its answers.
struct AgentPaneRequestCard: View {
  let request: AgentRequest
  let answer: (AgentAnswer) -> Void
  @State private var expanded = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: request.kind == .question ? "questionmark.bubble.fill" : "hand.raised.fill")
        .foregroundStyle(tokens.warning)
        .frame(width: 18)
        .padding(.top, 1)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 6) {
        Text(headline)
          .font(.callout)
          .fontWeight(.medium)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("pane.requestBanner.headline")
        Text(request.line)
          .font(.system(.caption, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .truncationMode(.middle)
          .help(request.line)
          .accessibilityIdentifier("pane.requestBanner.summary")
        if let detail = request.detail {
          disclosure
          if expanded {
            AgentRequestDetailText(detail: detail, maxHeight: 180)
              .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
              .accessibilityIdentifier("pane.requestBanner.detail")
          }
        }
        if request.isTerminalOnly {
          Text("Answer it in this terminal.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          AgentAnswerButtons(
            answers: request.answers, programName: request.program.name, showsKeys: false,
            identifierPrefix: "pane.requestBanner", answer: answer)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(10)
    .frame(maxWidth: 560, alignment: .leading)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8).strokeBorder(tokens.warning.opacity(0.4), lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    .padding(8)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(request.accessibilityLabel)
    .accessibilityIdentifier("pane.requestBanner")
  }

  /// "Claude Code is waiting for your permission".
  private var headline: String {
    let sentence = ProgramStatusPresentation.sentence(
      request.kind == .question ? .question : .permission)
    return "\(request.program.name) · \(sentence)"
  }

  private var disclosure: some View {
    Button {
      withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() }
    } label: {
      HStack(spacing: 4) {
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .rotationEffect(.degrees(expanded ? 90 : 0))
        Text(expanded ? "Hide the whole request" : "Show the whole request")
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(expanded ? "Hide the request's full text" : "Show the request's full text")
    .accessibilityIdentifier("pane.requestBanner.disclosure")
  }
}
