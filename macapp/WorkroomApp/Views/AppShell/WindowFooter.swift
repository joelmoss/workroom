import Defaults
import SwiftUI

/// Always mounted below the window content, independent of selection and sidebar visibility.
struct WindowFooter: View {
  static let height: CGFloat = 26
  /// The gap below which the divider before the notifications button shows (#480).
  static let dividerGap: CGFloat = 24

  @Default(.usageInWindowFooter) private var savedVisibility
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  /// The free space between the usage row and the notifications button.
  @State private var gap: CGFloat = .infinity
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let showsUsage = usage.showsWindowUsage(savedVisibility)
    HStack(spacing: 20) {
      // Every coding agent's usage, whatever is running (#480).
      if let connection = CodexBarConnection.setup,
        connection !== CodexBarConnection.nightly || connection.installation == nil,
        savedVisibility != false
      {
        CodexBarSetupPrompt(connection: connection)
      } else if showsUsage {
        if usage.usesDashboard {
          DashboardWindowUsage(footer: usage.dashboardFooter, loading: usage.isPolling)
            .layoutPriority(1)
        } else {
          CodingAgentUsageRow()
        }
      }
      Color.clear
        .frame(minWidth: 8, maxWidth: .infinity, maxHeight: 0)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { gap = $0 }
      // Always laid out, so showing it moves nothing; visible only once the usage row runs close.
      HStack(spacing: 10) {
        tokens.border.frame(width: 1, height: 14)
          .opacity(showsUsage && gap <= Self.dividerGap ? 1 : 0)
          .accessibilityHidden(true)
        NotificationsBarButton()
      }
    }
    .padding(.leading, 10)
    .font(.subheadline)
    .foregroundStyle(tokens.fgMuted)
    .lineLimit(1)
    .frame(height: Self.height)
    .padding(.bottom, 4)
    // The flat panel, or Glass's chrome backing under glass (#730).
    // Into the safe area, as the `.background(ThemeFill.panel)` style fill this replaced did.
    .background { ChromeBackground(role: .bar).ignoresSafeArea() }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("window.footer")
  }
}
