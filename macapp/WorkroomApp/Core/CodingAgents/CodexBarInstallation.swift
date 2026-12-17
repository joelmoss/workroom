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

  private static func verifiedApp(_ app: URL) -> Bool {
    signed(app, identifier: bundleID)
      && signed(app.appendingPathComponent(helper), identifier: "CodexBarCLI")
  }

  enum Discovery: Equatable, Sendable {
    case found(CodexBarInstallation)
    case missing
    case outdated(CodexBarInstallation)
    case probeFailed(URL)
  }

  @MainActor
  static func discover(minimum: SemanticVersion, selected: URL? = nil) async -> Discovery {
    if selected == nil { await ShellEnvironment.settled() }
    return await discover(
      minimum: minimum, selected: selected,
      running: NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .compactMap(\.bundleURL),
      installed: NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID),
      path: ShellEnvironment.path())
  }

  /// Check the helper itself, since a registered app might be missing it or point at an old
  /// build. A user-selected executable is exclusive, even when it has gone missing.
  static func discover(
    minimum: SemanticVersion, selected: URL? = nil, running: [URL], installed: [URL], path: String,
    verifyApp: @Sendable @escaping (URL) -> Bool = verifiedApp
  ) async -> Discovery {
    var candidates: [(URL, Source)] = []
    if let selected {
      candidates.append((selected, .selected))
    } else {
      candidates += running.map { ($0.appendingPathComponent(helper), .runningApp) }
      candidates += installed.map { ($0.appendingPathComponent(helper), .installedApp) }
      for directory in path.split(separator: ":") where directory.hasPrefix("/") {
        let url = URL(fileURLWithPath: String(directory)).appendingPathComponent("codexbar")
        candidates.append((url, .path))
      }
    }

    let files = FileManager.default
    let runner = StatusCommandRunner()
    var seen: Set<URL> = []
    var failure: Discovery?
    for (url, source) in candidates {
      guard !Task.isCancelled else { break }
      guard url.isFileURL, files.isExecutableFile(atPath: url.path) else { continue }
      let resolved = url.resolvingSymlinksInPath()
      guard seen.insert(resolved).inserted,
        (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      else { continue }

      // CodexBar also installs a PATH symlink to its helper. Apply the same check even if
      // Launch Services hasn't registered the app. Explicit selection allows custom builds.
      if source != .selected {
        let candidate = source == .path ? resolved : url
        if candidate.path.hasSuffix("/" + helper) {
          let app = candidate.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
          guard (try? await runBlocking { verifyApp(app) }) == true else { continue }
        }
      }
      guard !Task.isCancelled else { break }
      let result = await runner.run(
        url.path, ["--version"], in: files.homeDirectoryForCurrentUser.path, timeout: 5)
      let words = result.stdout.split(whereSeparator: \.isWhitespace)
      guard result.ok, !result.stdoutTruncated, words.count == 2, words[0] == "CodexBar",
        let version = SemanticVersion(String(words[1]))
      else {
        failure = failure ?? .probeFailed(url)
        continue
      }
      let installation = Self(executable: url, source: source, version: version)
      if version >= minimum { return .found(installation) }
      failure = failure ?? .outdated(installation)
    }
    return failure ?? .missing
  }
}
