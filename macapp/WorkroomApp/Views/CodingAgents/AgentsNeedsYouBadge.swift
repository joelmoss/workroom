import DesignSystem
import SwiftUI

/// The Agents tab's count of coding agents waiting on the user (#754), on its tab chip, its
/// title-bar tab and its Open Tabs row, in the waiting colour; nothing while none waits. A leaf
/// view: it alone reads the directory, so a request coming or going re-renders it, not the strip.
struct AgentsNeedsYouBadge: View {
  var directory: AgentsDirectory = .shared
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let count = directory.needsYouCount
    if count > 0 {
      Text("\(count)")
        .font(.system(size: 9.5, weight: .bold).monospacedDigit())
        .foregroundStyle(tokens.bg)
        .padding(.horizontal, 4)
        .frame(minWidth: 14, minHeight: 14)
        .background(Capsule().fill(tokens.warning))
        .help(Self.help(count))
        .accessibilityLabel(Self.help(count))
        .accessibilityIdentifier("agents.needsYouBadge")
    }
  }

  /// "1 coding agent needs you", "3 coding agents need you".
  static func help(_ count: Int) -> String {
    count == 1 ? "1 coding agent needs you" : "\(count) coding agents need you"
  }
}
