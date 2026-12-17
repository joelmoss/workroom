import AppKit
import Security
import WorkroomSystem

/// A version check selects an executable for dashboard-v1 development. It doesn't establish
/// that the CLI can collect in the background without prompting (ADR 0093).
struct CodexBarInstallation: Equatable, Sendable {
  enum Source: Equatable, Sendable {
    case runningApp, installedApp, path, selected
  }

  let executable: URL
  let source: Source
  let version: SemanticVersion

  private static let bundleID = "com.steipete.codexbar"
  private static let helper = "Contents/Helpers/CodexBarCLI"

  /// Developer ID requirements from the signed CodexBar 0.87.0 release. Pin the publisher,
  /// not a particular certificate, so the developer can renew it.
  private static func signed(_ url: URL, identifier: String) -> Bool {
    let rule = """
      identifier "\(identifier)" and anchor apple generic
      and certificate 1[field.1.2.840.113635.100.6.2.6] exists
      and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
      and certificate leaf[subject.OU] = "Y5PE65HELJ"
      """
    var code: SecStaticCode?
    var requirement: SecRequirement?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
      SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
      let requirement
    else { return false }
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
    return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
  }

  static func verifiedApp(_ app: URL) -> Bool {
    signed(app, identifier: bundleID)
      && signed(app.appendingPathComponent(helper), identifier: "CodexBarCLI")
  }

  private static func enclosingApp(of executable: URL) -> URL? {
    var directory = executable.deletingLastPathComponent()
    while directory.path != "/" {
      if directory.pathExtension.lowercased() == "app" { return directory }
      directory.deleteLastPathComponent()
    }
    return nil
  }

  enum Discovery: Equatable, Sendable {
    case found(CodexBarInstallation)
    case missing
    case cancelled
    case untrusted(URL)
    case outdated(CodexBarInstallation)
    case probeFailed(URL)
  }

  @MainActor
  static func discover(minimum: SemanticVersion, selected: URL? = nil) async -> Discovery {
    return await discover(
      minimum: minimum, selected: selected,
      running: NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .compactMap(\.bundleURL),
      installed: NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID))
  }

  /// Check the helper itself, since a registered app might be missing it or point at an old
  /// build. A user-selected executable is exclusive, even when it has gone missing.
  static func discover(
    minimum: SemanticVersion, selected: URL? = nil, running: [URL], installed: [URL],
    path: () async -> String = {
      let environment = await ShellEnvironment.refresh()
      return environment["PATH"] ?? ShellEnvironment.path()
    },
    verifyApp: @Sendable @escaping (URL) -> Bool = verifiedApp
  ) async -> Discovery {
    guard !Task.isCancelled else { return .cancelled }
    let files = FileManager.default
    let runner = StatusCommandRunner()
    var seen: Set<URL> = []
    var failure: Discovery?

    func probe(_ url: URL, source: Source, app: URL? = nil) async -> Discovery? {
      guard !Task.isCancelled else { return .cancelled }
      guard url.isFileURL, files.isExecutableFile(atPath: url.path) else { return nil }
      let resolved = url.resolvingSymlinksInPath()
      guard seen.insert(resolved).inserted,
        (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      else { return nil }

      // CodexBar also installs a PATH symlink to its helper. Apply the same check even if
      // Launch Services hasn't registered the app. Explicit selection allows custom builds.
      if source != .selected, let bundle = app ?? enclosingApp(of: resolved) {
        let expected = bundle.resolvingSymlinksInPath().appendingPathComponent(helper)
        guard resolved.path == expected.path,
          (try? await runBlocking { verifyApp(bundle) }) == true
        else {
          failure = failure ?? .untrusted(bundle)
          return nil
        }
      }
      guard !Task.isCancelled else { return .cancelled }
      let result = await runner.run(
        url.path, ["--version"], in: files.homeDirectoryForCurrentUser.path, timeout: 5)
      guard !Task.isCancelled else { return .cancelled }
      let words = result.stdout.split(whereSeparator: \.isWhitespace)
      guard result.ok, !result.stdoutTruncated, words.count == 2, words[0] == "CodexBar",
        let version = SemanticVersion(String(words[1]))
      else {
        failure = failure ?? .probeFailed(url)
        return nil
      }
      let installation = Self(executable: url, source: source, version: version)
      if version >= minimum { return .found(installation) }
      failure = failure ?? .outdated(installation)
      return nil
    }

    if let selected {
      let result = await probe(selected, source: .selected)
      return result ?? failure ?? .missing
    }
    for (apps, source) in [(running, Source.runningApp), (installed, .installedApp)] {
      for app in apps {
        if let result = await probe(app.appendingPathComponent(helper), source: source, app: app) {
          return result
        }
      }
    }
    // Re-read login-shell changes on retry, but never start a shell for an app or explicit choice.
    guard !Task.isCancelled else { return .cancelled }
    let searchPath = await path()
    for directory in searchPath.split(separator: ":") where directory.hasPrefix("/") {
      let url = URL(fileURLWithPath: String(directory)).appendingPathComponent("codexbar")
      if let result = await probe(url, source: .path) { return result }
    }
    guard !Task.isCancelled else { return .cancelled }
    return failure ?? .missing
  }
}
