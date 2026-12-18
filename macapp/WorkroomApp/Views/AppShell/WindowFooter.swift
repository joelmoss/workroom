import Defaults
import SwiftUI

/// Always mounted below the window content, independent of selection and sidebar visibility.
struct WindowFooter: View {
  static let height: CGFloat = 26
  /// The gap below which the divider before the notifications button shows (#480).
  static let dividerGap: CGFloat = 24

  @Default(.usageInWindowFooter) private var showsUsage
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  /// The free space between the usage row and the notifications button.
  @State private var gap: CGFloat = .infinity
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: 20) {
      // Every coding agent's usage, whatever is running (#480).
      if showsUsage {
        if let connection = CodexBarConnection.setup {
          CodexBarSetupPrompt(connection: connection)
        } else if usage.usesDashboard {
          let footer = usage.dashboardFooter.map(DashboardWindowStore.shared.preferences.window)
          // Hiding every account is a valid choice, not an empty CodexBar inventory.
          if footer?.groups.isEmpty != true || usage.dashboardFooter?.groups.isEmpty == true {
            DashboardUsageRow(footer: footer, loading: usage.isPolling)
              .layoutPriority(1)
          }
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
