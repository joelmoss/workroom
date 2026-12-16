import AppKit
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

  enum Discovery: Equatable, Sendable {
    case found(CodexBarInstallation)
    case missing
    case outdated(CodexBarInstallation)
    case probeFailed(URL)
  }

  @MainActor
  static func discover(minimum: SemanticVersion, selected: URL? = nil) async -> Discovery {
    let id = "com.steipete.codexbar"
    return await discover(
      minimum: minimum, selected: selected,
      running: NSRunningApplication.runningApplications(withBundleIdentifier: id)
        .compactMap(\.bundleURL),
      installed: NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id),
      path: ShellEnvironment.path())
  }

  /// Check the helper itself, since a registered app might be missing it or point at an old
  /// build. A user-selected executable is exclusive, even when it has gone missing.
  static func discover(
    minimum: SemanticVersion, selected: URL? = nil, running: [URL], installed: [URL], path: String,
    runner: StatusCommandRunning = StatusCommandRunner()
  ) async -> Discovery {
    var candidates: [(URL, Source)] = []
    if let selected {
      candidates.append((selected, .selected))
    } else {
      let helper = "Contents/Helpers/CodexBarCLI"
      candidates += running.map { ($0.appendingPathComponent(helper), .runningApp) }
      candidates += installed.map { ($0.appendingPathComponent(helper), .installedApp) }
      for directory in path.split(separator: ":") where directory.hasPrefix("/") {
        let url = URL(fileURLWithPath: String(directory)).appendingPathComponent("codexbar")
        candidates.append((url, .path))
      }
    }

    let files = FileManager.default
    var seen: Set<URL> = []
    var failure: Discovery?
    for (url, source) in candidates {
      guard !Task.isCancelled else { break }
      guard url.isFileURL, files.isExecutableFile(atPath: url.path) else { continue }
      let resolved = url.resolvingSymlinksInPath()
      guard seen.insert(resolved).inserted,
        (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      else { continue }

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
