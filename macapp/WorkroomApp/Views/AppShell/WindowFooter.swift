import Defaults
import SwiftUI

/// Always mounted below the window content, independent of selection and sidebar visibility.
struct WindowFooter: View {
  static let height: CGFloat = 26
  /// The gap below which the divider before the notifications button shows (#480).
  static let dividerGap: CGFloat = 24

  @Default(.usageInWindowFooter) private var savedVisibility
  @State private var showMigration = false
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  /// The free space between the usage row and the notifications button.
  @State private var gap: CGFloat = .infinity
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let connection = CodexBarConnection.setup
    VStack(spacing: 0) {
      if showMigration, let connection {
        CodexBarMigrationNotice(connection: connection, presented: $showMigration)
      }
      bar(connection)
    }
    .onAppear {
      if connection != nil {
        showMigration = NativeUsageMigration.takeNotice(preferences: .app, bridge: .shared)
      }
    }
  }

  @ViewBuilder private var dashboardUsage: some View {
    let inventory = usage.dashboardFooter
    let visible = inventory.map(DashboardWindowStore.shared.preferences.window)
    // Hiding every account is a valid choice, not an empty CodexBar inventory.
    if visible?.groups.isEmpty != true || inventory?.groups.isEmpty == true {
      DashboardUsageRow(footer: visible, loading: usage.isPolling)
    }
  }

  private func bar(_ connection: CodexBarConnection?) -> some View {
    let showsUsage = usage.showsWindowUsage(savedVisibility)
    return HStack(spacing: 20) {
      // Every coding agent's usage, whatever is running (#480).
      if let connection, connection.installation == nil {
        if !showMigration, savedVisibility != false {
          CodexBarSetupPrompt(connection: connection)
        }
      } else if showsUsage {
        if usage.usesDashboard {
          dashboardUsage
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
