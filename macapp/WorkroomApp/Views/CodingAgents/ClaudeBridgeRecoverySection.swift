import SwiftUI

/// Independent of the collector: a broken status line may never produce a reading.
struct ClaudeBridgeRecoverySection: View {
  @EnvironmentObject private var bridge: ClaudeUsageBridge
  @State private var failure: String?

  var body: some View {
    if bridge.recovery != .none {
      Section("Claude status line") {
        Text(guidance)
          .fixedSize(horizontal: false, vertical: true)
        HStack {
          Button("Remove") { perform(bridge.disable) }
            .disabled(!canRemove)
            .accessibilityIdentifier("settings.control.removeClaudeBridge")
          Button("Repair") { perform(bridge.repair) }
            .disabled(bridge.recovery != .repairable)
            .accessibilityIdentifier("settings.control.repairClaudeBridge")
          Button("Check Again") { bridge.refreshState() }
        }
      }
      .alert(
        "Workroom couldn’t change the Claude status line",
        isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
      ) {
        Button("Close", role: .cancel) {}
      } message: {
        Text(failure ?? "")
      }
    }
  }

  private var canRemove: Bool {
    [.repairable, .removable, .modifiedWrapper].contains(bridge.recovery)
  }

  private var guidance: String {
    switch bridge.recovery {
    case .none: return ""
    case .shared:
      return "Nightly shares this status line with Workroom Stable. Use Stable to change it."
    case .manual:
      if let issue = bridge.settingsIssue, let message = issue.errorDescription {
        return message
      }
      return "Workroom can’t verify the original setting. Restore statusLine from a backup in "
        + "~/.claude/settings.json, or remove that key yourself if you don’t want a status line."
    case .modifiedWrapper:
      return "The wrapper changed. Remove restores your previous setting and keeps the files. "
        + "If you enable usage again, Workroom creates a separate wrapper."
    case .repairable:
      return "Repair restores Workroom’s wrapper. Remove restores your previous Claude setting."
    case .removable:
      return "Claude runs Workroom’s wrapper. Remove restores your previous status-line setting."
    }
  }

  private func perform(_ action: () throws -> Void) {
    do {
      try action()
    } catch {
      failure =
        (error as? ClaudeUsageBridge.BridgeError)?.errorDescription
        ?? "Check that you can write to Claude’s settings and Workroom’s Agent Usage folder."
    }
  }
}
