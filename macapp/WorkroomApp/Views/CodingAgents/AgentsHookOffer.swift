import DesignSystem
import SwiftUI
import WorkroomDomain

/// The offer to install Workroom's coding agent hooks (#768): a card under the
/// Agents tab's header while it lists agents and in its empty state while it lists none. Shown
/// while Agents is on and the hooks were never offered (`AgentHooksInstaller.offerContent`);
/// Install installs them on this Mac and on each host, × dismisses it until they are removed.
/// After its own Install it says what came of it, with Codex's one-time review, until closed.
/// `inset` pads it only while it shows, so a hidden offer takes no room.
struct AgentsHookOffer: View {
  var inset = EdgeInsets()

  static let offerText =
    "Install Workroom's hooks to see what \(CodingAgent.namesWithAnd) are doing. "
    + AgentsLabDetail.extensionNote
  static let codexReviewText =
    "Codex asks you to review new hooks once: run /hooks in Codex and approve Workroom's."

  private var installer: AgentHooksInstaller { .shared }
  @Environment(\.themeTokens) private var tokens
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let content = installer.offerContent
    Group {
      if content != .hidden {
        line(content)
          .padding(inset)
          .transition(.opacity.combined(with: .move(edge: .top)))
      }
    }
    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: content)
  }

  @ViewBuilder private func line(_ content: AgentHooksInstaller.OfferContent) -> some View {
    switch content {
    case .hidden:
      EmptyView()
    case .offer:
      card(id: "agents.hookOffer") {
        glyph("point.3.connected.trianglepath.dotted", color: tokens.accent)
        message(Self.offerText)
        Spacer(minLength: Spacing.m)
        Button("Install") { installer.install(fromOffer: true) }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .help(
            "Install Workroom's hooks for \(CodingAgent.namesWithAnd) on this Mac, and on each host as "
              + "Workroom connects to it. They tell the Agents tab what each coding agent is doing. "
              + "Remove them any time in Settings ▸ Labs."
          )
          .accessibilityIdentifier("agents.hookOffer.install")
        close(
          help: "Don't offer the hooks again. You can install them any time in Settings ▸ Labs.",
          id: "agents.hookOffer.dismiss")
      }
    case .installing:
      card(id: "agents.hookOffer.installing") {
        ProgressView()
          .controlSize(.small)
          .help("Installing Workroom's hooks for \(CodingAgent.namesWithAnd) on this Mac")
        message("Installing Workroom's hooks…")
        Spacer(minLength: Spacing.m)
      }
    case .done(let said, let codexReview):
      card(id: "agents.hookOffer.done") {
        glyph("checkmark.circle.fill", color: tokens.success)
        message(codexReview ? "\(said) \(Self.codexReviewText)" : said)
        Spacer(minLength: Spacing.m)
        close(help: "Close this message", id: "agents.hookOffer.close")
      }
    case .failed(let why):
      card(id: "agents.hookOffer.failed") {
        glyph("exclamationmark.triangle.fill", color: tokens.warning)
        message(why)
        Spacer(minLength: Spacing.m)
        close(help: "Close this message", id: "agents.hookOffer.close")
      }
    }
  }

  private func card(id: String, @ViewBuilder content: () -> some View) -> some View {
    HStack(alignment: .center, spacing: Spacing.m) { content() }
      .padding(.vertical, Spacing.m)
      .padding(.leading, Spacing.l)
      .padding(.trailing, Spacing.m)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: Radius.m, style: .continuous).fill(tokens.accentSoft)
      )
      .overlay(
        RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
          .strokeBorder(tokens.accent.opacity(0.18), lineWidth: 1)
      )
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier(id)
  }

  private func glyph(_ name: String, color: Color) -> some View {
    Image(systemName: name)
      .font(.system(size: 13, weight: .medium))
      .foregroundStyle(color)
      .frame(width: 16)
      .accessibilityHidden(true)
  }

  private func message(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 12))
      .foregroundStyle(tokens.fg)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityIdentifier("agents.hookOffer.text")
  }

  private func close(help: String, id: String) -> some View {
    Button {
      installer.dismissOffer()
    } label: {
      Image(systemName: "xmark")
        .font(.system(size: 10, weight: .semibold))
        .frame(width: 20, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(AgentsHookOfferCloseStyle())
    .help(help)
    .accessibilityLabel(help)
    .accessibilityIdentifier(id)
  }
}

/// The offer's ×: dim until the pointer is on it, with a round wash under it then.
private struct AgentsHookOfferCloseStyle: ButtonStyle {
  @Environment(\.themeTokens) private var tokens
  @State private var hovered = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(hovered ? tokens.fg : tokens.fgMuted)
      .background(Circle().fill(hovered ? tokens.hover : .clear))
      .opacity(configuration.isPressed ? 0.6 : 1)
      .onHover { hovered = $0 }
  }
}
