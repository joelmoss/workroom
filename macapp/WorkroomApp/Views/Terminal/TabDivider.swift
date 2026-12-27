import DesignSystem
import SwiftUI

/// The hairline after a tab, in the gap before the next one: an idle tab has no fill of its own, so
/// this is what marks its end. One for every row of tabs; `TabStripDividers` says which show.
extension View {
  /// `spacing`: the row's, between this tab and the next. An overlay, so it is no part of the tab's
  /// measured width.
  func tabDivider(_ isShown: Bool, spacing: CGFloat) -> some View {
    overlay(alignment: .trailing) {
      if isShown { TabDividerLine().offset(x: spacing / 2 + 0.5) }
    }
  }
}

private struct TabDividerLine: View {
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Rectangle()
      // Stronger than `tokens.border`, which is too faint to say on its own where a tab ends.
      .fill(tokens.fg.opacity(0.25))
      .frame(width: 1, height: 20)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}
