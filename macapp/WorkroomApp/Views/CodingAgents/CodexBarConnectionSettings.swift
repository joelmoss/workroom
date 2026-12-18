import Defaults
import DesignSystem
import SwiftUI

extension CodexBarConnection {
  /// Before cutover, only an explicit isolated launch can mount setup. Never consult Launch
  /// Services or the user's login shell in a fixture, even after restoring automatic discovery.
  static let setup = makeSetup()

  #if DEBUG
    // macOS blocks execution of a script copied into the runner's sandbox. Only the installation
    // marker lives there; probe the original UI test resource directly.
    private nonisolated static func setupFixture(in root: String) async -> URL? {
      guard let path = ProcessInfo.processInfo.environment["WR_CODEXBAR_SETUP_CLI"],
        path.hasSuffix("/WorkroomAppUITests.xctest/Contents/Resources/SyntheticCodexBar.sh"),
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
      if Defaults[.codexBarFixtureRoot] != root {
        Defaults[.codexBarFixtureRoot] = root
        Defaults[.codexBarExecutable] = nil
        Defaults[.usageSetupDismissed] = nil
      }
      let connection = CodexBarConnection(
        selected: Defaults[.codexBarExecutable].map { URL(fileURLWithPath: $0) },
        saveSelection: { Defaults[.codexBarExecutable] = $0?.path },
        search: { selected, rejections in
          let fixture = await setupFixture(in: root)
          return await CodexBarInstallation.discover(
            minimum: minimum, selected: selected ?? fixture, running: [], installed: [],
            path: { @Sendable in root }, rejections: rejections)
        })
      connection.start()
      return connection
    #else
      return nil
    #endif
  }
}

struct CodexBarSetupPrompt: View {
  let connection: CodexBarConnection
  @Default(.usageSetupDismissed) private var dismissed
  @Default(.claudeUsageDeclined) private var declined
  @Environment(\.openSettings) private var openSettings

  var body: some View {
    if connection.discovery == .missing, !(dismissed ?? declined) {
      HStack(spacing: Spacing.m) {
        Button("Show Agent Usage…") {
          SettingsRoute.shared.show(pane: .agent)
          openSettings()
        }
        .accessibilityIdentifier("usage.setup")
        Button {
          dismissed = true
        } label: {
          Image(systemName: "xmark").padding(Spacing.xs)
        }
        .help("Don’t show again")
        .accessibilityLabel("Don’t show again")
        .accessibilityIdentifier("usage.dismiss")
      }
      .buttonStyle(.borderless)
    }
  }
}

struct DashboardDiagnosticsView: View {
  let report: DashboardDiagnostics
  @State private var feedback: String?

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.m) {
      Text(report.text).textSelection(.enabled)
      if let guidance = report.guidance { Text(guidance).foregroundStyle(.secondary) }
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
}

struct CodexBarConnectionSettings: View {
  let connection: CodexBarConnection
  @Default(.usageSetupDismissed) private var dismissed
  @Default(.claudeUsageDeclined) private var declined
  private static let releases = URL(string: "https://github.com/steipete/CodexBar/releases/latest")!

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.s) {
      if connection.checking {
        Text("Checking CodexBar…")
      } else {
        status
      }
      if let selected = connection.selected {
        Text(selected.path)
          .font(.caption)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      Text("This setup checks the CLI version without reading your usage.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .onChange(of: connection.checking) {
      if !connection.checking { AccessibilityNotification.Announcement(message).post() }
    }
    HStack {
      Button("Locate CodexBar…", action: locate)
      Button("Check Again") { connection.check(retry: true) }
        .disabled(connection.checking)
        .accessibilityIdentifier("usage.check")
    }
    if connection.selected != nil {
      Button("Use Automatic Discovery") { connection.select(nil) }
    }
    if dismissed ?? declined {
      Button("Show Setup Prompt When CodexBar Is Missing") { dismissed = false }
        .accessibilityIdentifier("usage.restore")
    }
    DisclosureGroup("Diagnostics") {
      DashboardDiagnosticsView(report: DashboardDiagnostics(connection: connection))
    }
  }

  @ViewBuilder private var status: some View {
    if connection.installation != nil {
      Text(message).accessibilityIdentifier("usage.compatible")
    } else {
      Text(message)
      if case .outdated = connection.discovery {
        Link("Update CodexBar", destination: Self.releases)
      } else {
        Link("Get CodexBar", destination: Self.releases)
      }
    }
  }

  private var message: String {
    let minimum = versionString(CodexBarConnection.minimum)
    switch connection.discovery {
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
    "\(copy.source.title): CodexBar \(versionString(copy.version))"
  }

  private func versionString(_ version: SemanticVersion) -> String {
    let core = version.core.map(String.init).joined(separator: ".")
    if version.prerelease.isEmpty { return core }
    return core + "-" + version.prerelease.joined(separator: ".")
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
