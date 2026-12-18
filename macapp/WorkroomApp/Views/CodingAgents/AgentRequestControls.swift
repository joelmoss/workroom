import AppKit
import DaemonConnection
import DesignSystem
import SwiftUI

// The controls every answering surface shares (#770, #771): the answer buttons, with what Always
// allow covers beside it; the request's full text on demand; and the reply field. The tab's rows,
// and the panel's preview both draw these, so the same request offers the same
// answers, worded the same, wherever it shows.

/// A request's answers, the first primary: each a button with its key (1–3) where it has one, as
/// the tab and the panel answer by key.
/// Always allow's scope, when it covers more than this request ("Bash(git commit:*)"), is drawn
/// beside its button and said in its tooltip and to VoiceOver, never left unsaid.
struct AgentAnswerButtons: View {
  let answers: [AgentAnswer]
  /// Who is answered, for the tooltips: "Claude Code".
  let programName: String
  /// The surface's accessibility identifier prefix: `agents.row` or `agents.panel`.
  let identifierPrefix: String
  /// Each answer shows and says its key: off where no key answers (the agent card).
  var showsKeys = true
  /// One under another, for a surface too narrow to set them in a row (the agent card).
  var stacked = false
  let answer: (AgentAnswer) -> Void

  var body: some View {
    let layout =
      stacked
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s))
      : AnyLayout(HStackLayout(spacing: Spacing.s))
    layout {
      ForEach(Array(answers.enumerated()), id: \.element.id) { index, answer in
        button(answer, key: showsKeys ? AgentAnswerKeys.key(at: index) : nil)
        if answer.decision == .always, let scope = answer.detail, !scope.isEmpty {
          AgentAlwaysScope(scope: scope)
            .accessibilityIdentifier("\(identifierPrefix).alwaysScope")
        }
      }
    }
  }

  private func button(_ answer: AgentAnswer, key: String?) -> some View {
    Button {
      self.answer(answer)
    } label: {
      HStack(spacing: Spacing.s) {
        Text(answer.label).lineLimit(1)
        if let key {
          Text(key)
            .font(.system(size: 10.5, design: .monospaced))
            .opacity(0.6)
            .accessibilityHidden(true)
        }
      }
    }
    .buttonStyle(AgentActionButtonStyle(kind: answer.isPrimary ? .primary : .secondary))
    .help(Self.help(answer, programName: programName, key: key))
    .accessibilityLabel(answer.accessibilityLabel)
    .accessibilityHint(key.map { "Or press \($0)" } ?? "")
    .accessibilityIdentifier("\(identifierPrefix).answer.\(answer.label)")
  }

  /// "Answer “Always Allow” to Claude Code: covers Bash(git commit:*) for the rest of this
  /// session (2)".
  static func help(_ answer: AgentAnswer, programName: String, key: String?) -> String {
    var text = "Answer “\(answer.label)” to \(programName)"
    if let detail = answer.detail, !detail.isEmpty {
      text +=
        answer.decision == .always
        ? ": covers \(AgentAlwaysScope.forSession(detail))" : ": \(detail)"
    } else if answer.decision == .always {
      text += " for the rest of this session"
    }
    if let key { text += " (\(key))" }
    return text
  }
}

/// What Always allow covers beyond the request, beside its button: "covers Bash(git commit:*)".
struct AgentAlwaysScope: View {
  let scope: String
  @Environment(\.themeTokens) private var tokens

  /// Some scopes already name the duration, such as "every edit this session".
  static func forSession(_ scope: String) -> String {
    scope.hasSuffix(" this session") ? scope : "\(scope) for the rest of this session"
  }

  var body: some View {
    HStack(spacing: 3) {
      Text("covers")
        .foregroundStyle(tokens.fgDim)
      Text(scope)
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(tokens.fgMuted)
        // One line, cut in the middle, so the answers stay one 22 pt row in a narrow pane: the
        // tooltip has all of it.
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .font(.system(size: 11))
    .help("Always allow covers \(Self.forSession(scope)), not only this request")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Always allow covers \(scope)")
  }
}

/// The request's full text behind a small button: the whole command, an edit's strings, a
/// patch, in a popover, monospaced and selectable, marked when the daemon cut it.
struct AgentRequestDetailButton: View {
  let request: AgentRequest
  let identifierPrefix: String
  /// Whether the popover is up, when a surface needs to know (the Agents panel takes it down on
  /// Escape before closing); nil keeps it the button's own.
  var isShowing: Binding<Bool>?
  @State private var ownShowing = false
  @Environment(\.themeTokens) private var tokens

  private var showingBinding: Binding<Bool> { isShowing ?? $ownShowing }
  private var showing: Bool { showingBinding.wrappedValue }

  var body: some View {
    if let detail = request.detail {
      Button {
        showingBinding.wrappedValue.toggle()
      } label: {
        Image(systemName: "text.viewfinder")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(showing ? tokens.fg : tokens.fgMuted)
          .frame(width: 20, height: 18)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(request.kind == .question ? "Show the whole question" : "Show the whole request")
      .accessibilityLabel(
        request.kind == .question ? "Show the whole question" : "Show the whole request"
      )
      .accessibilityIdentifier("\(identifierPrefix).requestDetail")
      .popover(isPresented: showingBinding, arrowEdge: .bottom) {
        AgentRequestDetailText(detail: detail)
          .frame(width: 460)
          .accessibilityIdentifier("\(identifierPrefix).requestDetail.text")
      }
    }
  }
}

/// A request's full text: monospaced, selectable, scrolling past 280 pt, with a note when the
/// daemon cut it at 16 KiB.
struct AgentRequestDetailText: View {
  let detail: ProgramStatusHeldDetail
  private static let maxHeight: CGFloat = 280
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ScrollView {
        Text(detail.text)
          .font(.system(size: 11.5, design: .monospaced))
          .lineSpacing(2)
          .foregroundStyle(tokens.fg)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(Spacing.l)
      }
      .frame(maxHeight: Self.maxHeight)
      .fixedSize(horizontal: false, vertical: true)
      if detail.truncated {
        Hairline()
        Label("Cut at 16 KB. The program has the whole request.", systemImage: "scissors")
          .font(.system(size: 11))
          .foregroundStyle(tokens.fgMuted)
          .padding(.horizontal, Spacing.l)
          .padding(.vertical, Spacing.s)
          .help("Workroom shows the first 16 KB of a request; the program asks about all of it")
          .accessibilityIdentifier("agents.requestDetail.cut")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(detail.truncated ? "The whole request, cut short" : "The whole request")
  }
}

/// A row's reply field (#754's "Replying in your own words"): type, then ↩ types it into the
/// session followed by Return, through `terminal.send`, so it works with no tab open and on a
/// connected host. It never focuses the terminal or clears its mark. Off while a request is held:
/// the answers are how to answer that.
struct AgentReplyField: View {
  let sessionID: UUID
  let programName: String
  /// A request is held: the field is off, with a note saying why.
  let isHeld: Bool
  /// The surface's accessibility identifier prefix: `agents.row`, `agents.panel`.
  let identifierPrefix: String
  /// Takes the keys as it appears: the Agents tab's field, which opens when asked for.
  var takesFocusOnAppear = false
  /// Told as the field takes and loses the keys, so its surface's own keys (1–3, ↩, typing to
  /// filter) stand aside while the user writes.
  var onFocusChange: (Bool) -> Void = { _ in }
  /// Escape: the surface takes the keys back.
  var onEscape: () -> Void = {}

  /// The note in the field while a request is held.
  /// No "above": the panel draws its answers under the field.
  static let heldNote = "Answer the request first"

  private enum Phase: Equatable {
    case idle, sending, sent
    case failed(String)
  }

  @State private var text = ""
  @State private var state: Phase = .idle
  @FocusState private var focused: Bool
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: Spacing.s) {
        Image(systemName: isHeld ? "lock" : "arrowshape.turn.up.left")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(tokens.fgDim)
          .frame(width: 11)
          .accessibilityHidden(true)
        TextField(
          "", text: $text,
          prompt: Text(isHeld ? Self.heldNote : "Reply to \(programName)…")
            .foregroundStyle(tokens.fgDim)
        )
        .textFieldStyle(.plain)
        .font(.system(size: 12))
        .foregroundStyle(tokens.fg)
        .focused($focused)
        // Off while a request is held, but never under the user's fingers: a request that
        // arrives mid-reply leaves the field with the keys (↩ sends nothing, and the note says
        // why), so the next digit types here rather than answering it. Once it lets go, it's off.
        .disabled(isHeld && !focused)
        .onSubmit(send)
        .onKeyPress(.escape) {
          focused = false
          onEscape()
          return .handled
        }
        .help(
          isHeld
            ? "\(Self.heldNote): while \(programName) waits on a request, its answers are how to "
              + "answer it"
            : "Type a reply, then press Return: Workroom types it into the terminal and presses "
              + "Return, without opening it"
        )
        .accessibilityLabel("Reply to \(programName)")
        .accessibilityValue(isHeld ? Self.heldNote : text)
        .accessibilityHint(
          isHeld ? "" : "Return types your reply into its terminal, then presses Return"
        )
        .accessibilityIdentifier("\(identifierPrefix).reply")
        trailing
      }
      .padding(.horizontal, Spacing.m)
      .frame(height: 26)
      .background(
        RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
          .fill(isHeld ? Color.clear : tokens.bg.opacity(0.6))
      )
      .overlay(
        RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
          .strokeBorder(focused ? tokens.accent.opacity(0.7) : tokens.border, lineWidth: 1)
      )
      .opacity(isHeld ? 0.7 : 1)
      .animation(.easeOut(duration: 0.12), value: focused)
      if isHeld, focused {
        Text("\(Self.heldNote): \(programName) is waiting on a request.")
          .font(.system(size: 11))
          .foregroundStyle(tokens.warning)
          .accessibilityIdentifier("\(identifierPrefix).reply.held")
      } else if case .failed(let why) = state {
        Text(why)
          .font(.system(size: 11))
          .foregroundStyle(tokens.failure)
          .accessibilityIdentifier("\(identifierPrefix).reply.error")
      }
    }
    .onChange(of: focused) { _, now in onFocusChange(now) }
    // A turn later, once the field is in the window and can take first responder.
    .onAppear { if takesFocusOnAppear { DispatchQueue.main.async { focused = true } } }
    // A row that goes (it moved to another group, a filter hid it) never says it lost the keys
    // through `focused`, so it says so here: the tab's keys must not stay stood aside.
    .onDisappear { onFocusChange(false) }
    .onChange(of: isHeld) { _, held in
      if held, focused {
        AccessibilityNotification.Announcement(
          "\(programName) is waiting on a request. Answer it before replying."
        ).post()
      }
    }
    .onChange(of: text) { _, _ in
      if case .failed = state { state = .idle }
    }
  }

  @ViewBuilder private var trailing: some View {
    switch state {
    case .sending:
      ProgressView().controlSize(.mini)
        .accessibilityLabel("Sending")
    case .sent:
      Label("Sent", systemImage: "checkmark")
        .labelStyle(.titleAndIcon)
        .font(.system(size: 11))
        .foregroundStyle(tokens.success)
        .transition(.opacity)
        .accessibilityIdentifier("\(identifierPrefix).reply.sent")
    default:
      if !isHeld, !text.isEmpty {
        Text("↩")
          .font(.system(size: 10.5))
          .foregroundStyle(tokens.fgDim)
          .help("Press Return to send")
          .accessibilityHidden(true)
      }
    }
  }

  private func send() {
    let typed = text
    let reply = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !isHeld, !reply.isEmpty, state != .sending,
      let session = AgentsDirectory.shared.session(sessionID)
    else { return }
    state = .sending
    Task { @MainActor in
      let outcome = await AgentRepliers.shared.reply(reply, to: session)
      switch outcome {
      case .sent:
        // What was typed while it sent is the next reply, not this one: it stays.
        if text == typed { text = "" }
        withAnimation { state = .sent }
        AccessibilityNotification.Announcement("Reply sent to \(programName)").post()
        try? await Task.sleep(for: .seconds(2))
        if state == .sent { withAnimation { state = .idle } }
      case .failed(let why):
        state = .failed(why)
        AccessibilityNotification.Announcement(why).post()
      }
    }
  }
}
