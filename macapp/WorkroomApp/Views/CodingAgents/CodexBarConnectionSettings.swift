import Defaults
import DesignSystem
import SwiftUI

extension CodexBarConnection {
  /// Never consult Launch Services or the user's login shell in a setup fixture.
  private static let setupConnection = makeSetup()
  static var setup: CodexBarConnection? {
    if let live { return live }
    guard let setupConnection, !CodingAgentUsageMonitor.shared.usesDashboard else { return nil }
    return setupConnection
  }

  /// Dev and Nightly have no accounts to show until CodexBar is found.
  static var awaitingInstallation: Bool {
    guard let live else { return false }
    return live.installation == nil
  }

  #if DEBUG
    static var previewInstallationRequested = false
    private nonisolated static let testCLI =
      "/WorkroomAppUITests.xctest/Contents/Resources/SyntheticCodexBar.sh"

    // macOS blocks execution of a script copied into the runner's sandbox. Only the installation
    // marker lives there; probe the original UI test resource directly.
    private nonisolated static func setupFixture(in root: String) async -> URL? {
      guard let path = ProcessInfo.processInfo.environment["WR_CODEXBAR_SETUP_CLI"],
        path.hasSuffix(testCLI),
        FileManager.default.fileExists(atPath: root + "/installed")
      else { return nil }
      return URL(fileURLWithPath: path)
    }
  #endif

  private static func makeSetup() -> CodexBarConnection? {
    #if DEBUG
      let arguments = CommandLine.arguments
      guard UITestFixture.fixtureFlag, !arguments.contains("-WorkroomDashboardOnce"),
        UITestFixture.scheduledDashboard == nil,
        let index = arguments.firstIndex(of: "-WorkroomCodexBarSetup"),
        let root = arguments.dropFirst(index + 1).first, root.hasPrefix("/"),
        !root.contains(":")
      else { return nil }
      let environment = ProcessInfo.processInfo.environment
      if Defaults[.codexBarFixtureRoot] != root {
        Defaults[.codexBarFixtureRoot] = root
        Defaults[.codexBarExecutable] = nil
        Defaults[.usageSetupDismissed] = nil
        Defaults[.nativeUsageDisplayed] = false
        Defaults[.nativeUsageMigrationChecked] = false
        Defaults[.claudeUsageDeclined] = false
        // A fresh preview root is a first-time setup, so neither footer has been opted into yet.
        // Other fixture launches persist the opt-ins they seed (`applyFixtureDefaults`), and the
        // sandboxed UI-test runner cannot clear the app's preferences domain.
        if environment["WR_DASHBOARD_FIXTURE"] == "preferences" {
          Defaults.reset(.usageInWindowFooter, .usageInPaneFooter)
        }
      }
      let preview = environment["WR_CODEXBAR_SETUP_CLI"].flatMap { path -> URL? in
        guard environment["WR_DASHBOARD_FIXTURE"] == "preferences",
          path.hasPrefix("/"),
          path.hasSuffix("/WorkroomAppUITests/SyntheticCodexBar.sh") || path.hasSuffix(testCLI)
        else { return nil }
        return URL(fileURLWithPath: path)
      }
      let connection = CodexBarConnection(
        selected: Defaults[.codexBarExecutable].map { URL(fileURLWithPath: $0) },
        saveSelection: { Defaults[.codexBarExecutable] = $0?.path },
        search: { selected, rejections, _ in
          if preview != nil, selected == nil, !previewInstallationRequested { return .missing }
          let fixture = await setupFixture(in: root)
          let result = await CodexBarInstallation.discover(
            minimum: minimum, selected: selected ?? fixture, running: [], installed: [],
            path: { @Sendable in root }, rejections: rejections)
          if let preview, !Task.isCancelled {
            // Never read usage from the discovered or user-selected executable.
            if case .found = result {
              CodingAgentUsageMonitor.shared.setSetupPreview(preview)
            } else if result != .cancelled {
              CodingAgentUsageMonitor.shared.setSetupPreview(nil)
            }
          }
          return result
        })
      connection.start()
      return connection
    #else
      return nil
    #endif
  }
}

struct CodexBarMigrationNotice: View {
  let connection: CodexBarConnection
  @Binding var presented: Bool
  @Default(.usageInWindowFooter) private var windowUsage
  @Default(.usageInPaneFooter) private var paneUsage
  private var terminalOnly: Bool { windowUsage == false && paneUsage }
  @Environment(\.themeTokens) private var tokens
  @Environment(\.openSettings) private var openSettings

  private var detail: String {
    if terminalOnly {
      if connection.installation != nil {
        return
          "Claude usage is only available in the window footer. Turn it on to see usage for all visible accounts."
      }
      return
        "Claude usage needs CodexBar and the window footer. Turn on the window footer after setup."
    }
    return switch connection.discovery {
    case .found:
      "CodexBar is connected. Your footer settings haven’t changed."
    case .missing:
      "Install the CodexBar app or CLI to see your meters again. Your footer settings haven’t changed."
    case .outdated:
      "Update CodexBar to see your meters again. Your footer settings haven’t changed."
    case .untrusted, .probeFailed:
      "Check your CodexBar installation to see your meters again. Your footer settings haven’t changed."
    case nil, .cancelled:
      "Checking for CodexBar… Your footer settings haven’t changed."
    }
  }

  var body: some View {
    HStack(spacing: Spacing.m) {
      Image(systemName: "chart.bar.fill")
        .foregroundStyle(tokens.accent)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: Spacing.xxs) {
        Text("Agent usage now comes from CodexBar").fontWeight(.medium)
        Text(detail)
          .foregroundStyle(tokens.fgMuted)
          .accessibilityIdentifier("usage.migration.detail")
        if terminalOnly, connection.installation != nil {
          Button("Show in Window Footer") {
            windowUsage = true
            presented = false
          }
          .controlSize(.small)
          .accessibilityIdentifier("usage.migration.showWindow")
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      Button(connection.installation == nil ? "Set Up Usage…" : "Usage Settings…") {
        SettingsRoute.shared.show(pane: .agent)
        openSettings()
        presented = false
      }
      .controlSize(.small)
      .fixedSize()
      .accessibilityIdentifier("usage.migration.settings")
      Button {
        if connection.installation == nil { Defaults[.usageSetupDismissed] = true }
        presented = false
      } label: {
        Image(systemName: "xmark")
      }
      .buttonStyle(ToolbarIconButtonStyle(wellSize: 20, horizontalPadding: 0))
      .help(connection.installation == nil ? "Don’t show setup again" : "Dismiss usage notice")
      .accessibilityLabel(
        connection.installation == nil ? "Don’t show setup again" : "Dismiss usage notice"
      )
      .accessibilityIdentifier("usage.migration.dismiss")
    }
    .font(.callout)
    .foregroundStyle(tokens.fg)
    .padding(.horizontal, Spacing.l)
    .padding(.vertical, Spacing.m)
    .background(tokens.accentSoft)
    .accessibilityElement(children: .contain)
    .onChange(of: detail, initial: true) {
      AccessibilityNotification.Announcement("Agent usage now comes from CodexBar. \(detail)")
        .post()
    }
  }
}

struct CodexBarSetupPrompt: View {
  let connection: CodexBarConnection
  @Default(.usageSetupDismissed) private var dismissed
  @Default(.claudeUsageDeclined) private var declined
  @Environment(\.openSettings) private var openSettings

  var body: some View {
    if connection.discovery != nil, connection.installation == nil, !(dismissed ?? declined) {
      HStack(spacing: Spacing.xs) {
        Group {
          Button {
            SettingsRoute.shared.show(pane: .agent)
            openSettings()
          } label: {
            Text("Set Up Agent Usage with CodexBar…").padding(.horizontal, Spacing.s)
          }
          .accessibilityIdentifier("usage.setup")
          Button {
            dismissed = true
          } label: {
            Image(systemName: "xmark")
          }
          .help("Don’t show again")
          .accessibilityLabel("Don’t show again")
          .accessibilityIdentifier("usage.dismiss")
        }
        .buttonStyle(ToolbarIconButtonStyle(wellSize: 20, horizontalPadding: 0))
      }
    }
  }
}

struct DashboardDiagnosticsDisclosure: View {
  let report: () -> DashboardDiagnostics
  @State private var expanded = false

  var body: some View {
    if let guidance = report().guidance {
      Text(guidance).font(.callout).foregroundStyle(.secondary)
    }
    Button {
      expanded.toggle()
    } label: {
      HStack(spacing: Spacing.xs) {
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .frame(width: 12, height: 12)
          .rotationEffect(.degrees(expanded ? 90 : 0))
          .accessibilityHidden(true)
        Text("Diagnostics")
      }
      .font(.caption)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("usage.diagnostics")
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    .onChange(of: SettingsRoute.shared.requests) { expanded = false }
    if expanded {
      TimelineView(.periodic(from: .now, by: 60)) { _ in
        DashboardDiagnosticsView(report: report())
          .font(.caption)
          .controlSize(.small)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
}

private struct DashboardDiagnosticsView: View {
  let report: DashboardDiagnostics
  @State private var feedback: String?

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.m) {
      Grid(alignment: .leading, horizontalSpacing: Spacing.l, verticalSpacing: Spacing.s) {
        row("Connection", report.connection)
        row("Source", report.source)
        row("Version", report.version)
        row("Mode", report.mode)
        row(
          "Last check", report.checked?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
        row("Accounts", report.accounts)
      }
      .textSelection(.enabled)
      Button("Copy Diagnostics") {
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        let copied = clipboard.setString(report.text, forType: .string)
        let message = copied ? "Diagnostics copied" : "Couldn’t copy diagnostics. Try again."
        feedback = message
        AccessibilityNotification.Announcement(message).post()
      }
      .accessibilityIdentifier("dashboard.copyDiagnostics")
      if let feedback { Text(feedback).font(.caption) }
      #if DEBUG
        if let fixture = UITestFixture.scheduledDashboard, fixture.paused {
          Text("Paused after request \(fixture.requests)")
          Button("Advance one minute") { fixture.advance() }
        }
      #endif
    }
    .fixedSize(horizontal: false, vertical: true)
    .onChange(of: report.text) { feedback = nil }
  }

  private func row(_ label: String, _ value: String) -> some View {
    GridRow(alignment: .firstTextBaseline) {
      Text(label).foregroundStyle(.secondary).fixedSize()
      Text(value).fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }
}

struct CodexBarConnectionSettings: View {
  let connection: CodexBarConnection
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var retries = 0
  private static let releases = URL(string: "https://github.com/steipete/CodexBar/releases/latest")!

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.s) {
      Text("Workroom now uses CodexBar for agent usage")
        .fontWeight(.medium)
      Text("Set up your accounts in CodexBar. You can keep using Workroom without usage meters.")
        .foregroundStyle(.secondary)
      if connection.checking && connection.discovery == nil {
        Text("Checking CodexBar…")
      } else {
        status
      }
      Text(
        "Use cswap? In CodexBar’s Claude settings, turn on “Read accounts from claude-swap” and choose your cswap executable."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      if let selected = connection.selected {
        Text(selected.path)
          .font(.caption)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      if connection.installation != nil, connection !== CodexBarConnection.live {
        Text("This setup checks the CLI version without reading your usage.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .onChange(of: connection.checking) {
      if !connection.checking { AccessibilityNotification.Announcement(message).post() }
    }
    HStack {
      Button("Locate CodexBar…", action: locate)
      Button {
        #if DEBUG
          CodexBarConnection.previewInstallationRequested = true
        #endif
        retries += 1
        connection.check(retry: true)
      } label: {
        Label {
          Text("Check Again")
        } icon: {
          Image(systemName: "arrow.triangle.2.circlepath")
            .font(.caption.weight(.regular))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(reduceMotion ? 0 : Double(retries) * 360))
            .animation(.easeInOut(duration: 0.5), value: retries)
        }
        .labelStyle(.titleAndIcon)
      }
      .disabled(connection.checking)
      .accessibilityValue(connection.checking ? "Checking CodexBar" : "")
      .accessibilityIdentifier("usage.check")
    }
    if connection.selected != nil {
      Button("Use Automatic Discovery") { connection.select(nil) }
    }
    DashboardDiagnosticsDisclosure {
      if connection === CodexBarConnection.live, connection.installation != nil {
        return usage.dashboardDiagnostics
      }
      return DashboardDiagnostics(connection: connection)
    }
  }

  @ViewBuilder private var status: some View {
    if connection.installation != nil {
      Text(message).accessibilityIdentifier("usage.compatible")
    } else {
      let warning = WarningLabel(message)
      let download = Link(downloadTitle, destination: Self.releases)
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
          warning
          download
        }.fixedSize()
        VStack(alignment: .leading, spacing: Spacing.s) {
          warning
          download
        }
      }
    }
  }

  private var downloadTitle: String {
    if case .outdated = connection.discovery { return "Update CodexBar" }
    return "Get CodexBar for free"
  }

  private var message: String {
    let minimum = CodexBarConnection.minimum.dashboardDisplayVersion
    switch connection.discovery {
    case .found(let copy) where connection === CodexBarConnection.live:
      return "\(description(copy)) is connected."
    case .found(let copy):
      return "\(description(copy)) is compatible with dashboard v1."
    case .outdated(let copy):
      return "\(description(copy)) needs an update. Install CodexBar \(minimum) or later."
    case .untrusted:
      return "Workroom couldn’t verify the CodexBar app. Install a signed release."
    case .probeFailed:
      return "The CLI didn’t report a valid CodexBar version. Check its location and try again."
    case .missing where connection.selected != nil:
      return "The selected CodexBar CLI is missing or isn’t executable. Choose another copy."
    case .missing:
      return "CodexBar wasn’t found. Install the app or CLI, version \(minimum) or later."
    case nil, .cancelled:
      return "Check for a compatible CodexBar installation."
    }
  }

  private func description(_ copy: CodexBarInstallation) -> String {
    "\(copy.source.title): CodexBar \(copy.version.dashboardDisplayVersion)"
  }

  private func locate() {
    let panel = NSOpenPanel()
    panel.message = "Choose a trusted CodexBar app or CLI. Workroom will run its version check."
    panel.prompt = "Check Version"
    panel.resolvesAliases = false
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      if url.pathExtension.lowercased() == "app" {
        connection.select(url.appendingPathComponent("Contents/Helpers/CodexBarCLI"))
      } else {
        connection.select(url)
      }
    }
  }
}
