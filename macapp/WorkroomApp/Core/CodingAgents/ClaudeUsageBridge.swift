import AppKit
import Combine
import Foundation

/// The Claude status line that Stable 3.3.0 and earlier installed to read usage. Workroom no longer
/// installs it (ADR 0093): this only puts back the user's own, or repairs what is still connected.
@MainActor
final class ClaudeUsageBridge: ObservableObject {
  /// The app's one bridge — see `CodingAgentUsageMonitor.shared` for why a named instance exists.
  static let shared = ClaudeUsageBridge()

  enum Recovery {
    case none, shared, manual, removable, repairable, modifiedWrapper
  }

  enum BridgeError: LocalizedError, Equatable {
    case invalidSettings
    case missingMetadata
    case settingChanged
    case unsafeFile
    case unsafeSettings
    case sharedBridge

    var errorDescription: String? {
      switch self {
      case .sharedBridge: return "Use Workroom Stable to change the shared Claude status line."
      case .unsafeFile: return "Check the Claude bridge files in Workroom’s Agent Usage folder."
      case .unsafeSettings:
        return "Workroom can’t safely read ~/.claude/settings.json. Check that you own ~/.claude "
          + "and settings.json, that neither is a symbolic link, and that settings.json is a "
          + "readable, regular file with no other hard links."
      case .invalidSettings:
        return "Workroom can’t read ~/.claude/settings.json. Check that it’s a valid JSON object."
      case .missingMetadata:
        return
          "Workroom can’t verify your previous status line. Check statusLine in ~/.claude/settings.json."
      case .settingChanged:
        return
          "Claude's status-line setting changed after Workroom enabled usage. It was not overwritten."
      }
    }
  }

  nonisolated static let defaultDirectory = FileManager.default.applicationSupport()
    .appendingPathComponent("Workroom/Agent Usage", isDirectory: true)

  @Published private var installation: Recovery = .none
  private(set) var settingsIssue: BridgeError?

  var recovery: Recovery {
    if nightly, installation != .none { return .shared }
    return installation
  }

  let settingsURL: URL
  let directoryURL: URL
  let nightly: Bool
  var wrapperURL: URL { directoryURL.appendingPathComponent("claude-status-line-bridge.sh") }
  var metadataURL: URL { directoryURL.appendingPathComponent("claude-status-line-metadata.json") }
  var cacheURL: URL { directoryURL.appendingPathComponent("claude-rate-limits.json") }
  /// The wrapper's per-invocation temp files. Part of its text, so it can't move.
  private var scratchDirectoryURL: URL {
    directoryURL.appendingPathComponent("tmp", isDirectory: true)
  }

  private let fileManager: FileManager
  private let beforeRestore: () throws -> Void
  private var activationObserver: AnyCancellable?

  init(
    settingsURL: URL? = nil,
    directoryURL: URL? = nil,
    nightly: Bool = ReleaseChannel.isNightlyBuild,
    fileManager: FileManager = .default,
    notificationCenter: NotificationCenter = .default,
    beforeRestore: @escaping () throws -> Void = {}
  ) {
    let interval = LaunchSignposts.begin("Claude usage bridge initialization")
    defer { LaunchSignposts.end("Claude usage bridge initialization", interval) }
    var settingsURL = settingsURL
    var directoryURL = directoryURL
    #if DEBUG
      if AppEnvironment.current.isFixture, UITestFixture.fixtureFlag,
        let token = ProcessInfo.processInfo.environment["WORKROOM_UI_CLAUDE_BRIDGE_ID"],
        let id = UUID(uuidString: token),
        let index = CommandLine.arguments.firstIndex(of: "-WorkroomCodexBarSetup"),
        let path = CommandLine.arguments.dropFirst(index + 1).first,
        path.hasSuffix("/workroom-agent-usage-ui-\(id.uuidString)"),
        Self.isRunnerTemporaryDirectory(URL(fileURLWithPath: path).deletingLastPathComponent())
      {
        // Keep both files directly under the runner's private directory so readFile checks
        // that directory itself with lstat. The sandboxed runner has its own temporary directory.
        let root = URL(fileURLWithPath: path, isDirectory: true)
        settingsURL = settingsURL ?? root.appendingPathComponent("settings.json")
        directoryURL = directoryURL ?? root
      } else if AppEnvironment.current.isFixture {
        let fixtureRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
          "workroom-agent-usage-ui-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        settingsURL = settingsURL ?? fixtureRoot.appendingPathComponent(".claude/settings.json")
        directoryURL = directoryURL ?? fixtureRoot.appendingPathComponent("Agent Usage")
      }
    #endif
    self.settingsURL =
      settingsURL
      ?? FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".claude/settings.json")
    self.directoryURL = directoryURL ?? ClaudeUsageBridge.defaultDirectory
    self.nightly = nightly
    self.fileManager = fileManager
    self.beforeRestore = beforeRestore
    refreshState()
    if nightly {
      // Stable can disconnect the bridge, or an older one install it, while Nightly is inactive.
      activationObserver =
        notificationCenter
        .publisher(for: NSApplication.didBecomeActiveNotification)
        .sink { [weak self] _ in self?.refreshState() }
    }
  }

  #if DEBUG
    private static func isRunnerTemporaryDirectory(_ directory: URL) -> Bool {
      let path = directory.standardizedFileURL.path
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      return path == FileManager.default.temporaryDirectory.standardizedFileURL.path
        || (path.hasPrefix("\(home)/Library/Containers/") && path.hasSuffix("/Data/tmp"))
        || (path.hasPrefix("/private/var/folders/") && path.contains("/T/"))
    }
  #endif

  func refreshState() {
    settingsIssue = nil
    let settings: [String: Any]
    do {
      settings = try readSettingsAllowingMissing()
    } catch {
      settingsIssue = error as? BridgeError
      installation = hasBridgeEvidence ? .manual : .none
      return
    }
    guard let current = settings["statusLine"] as? [String: Any],
      current["command"] as? String == installedCommand
    else {
      installation = .none
      return
    }
    guard equalJSON(current, installed), (try? priorStatusLine(readMetadata())) != nil else {
      installation = .manual
      return
    }
    do {
      try verifyWrapper()
      installation =
        fileManager.isExecutableFile(atPath: wrapperURL.path) ? .removable : .repairable
    } catch {
      installation = .modifiedWrapper
    }
  }

  private var hasBridgeEvidence: Bool {
    guard (try? checkDirectory(directoryURL)) != nil else { return false }
    var info = stat()
    return lstat(wrapperURL.path, &info) == 0 || lstat(metadataURL.path, &info) == 0
  }

  func repair() throws {
    guard !nightly else { throw BridgeError.sharedBridge }
    defer { refreshState() }
    _ = try installedSettings()
    _ = try priorStatusLine(readMetadata())
    try verifyWrapper()
    if !fileManager.isExecutableFile(atPath: wrapperURL.path) {
      try writeFile(wrapperData, to: wrapperURL, permissions: 0o700) { try verifyWrapper() }
    }
  }

  private func installedSettings() throws -> [String: Any] {
    let settings = try readSettingsAllowingMissing()
    guard let current = settings["statusLine"], equalJSON(current, installed) else {
      throw BridgeError.settingChanged
    }
    return settings
  }

  /// Puts back the status line Stable replaced, now that CodexBar supplies usage (ADR 0093). Every
  /// launch calls it, since someone can roll back and enable the bridge again. An edited wrapper
  /// may be the status line someone wants, so only an explicit Remove disconnects that.
  func restoreForStableCutover() throws {
    guard !nightly else { return }
    let current = try readSettingsAllowingMissing()["statusLine"] as? [String: Any]
    guard current?["command"] as? String == installedCommand else { return }
    try verifyWrapper()
    try disconnect(acceptingEmptyRecord: true)
  }

  func disable() throws {
    guard !nightly else { throw BridgeError.sharedBridge }
    try disconnect(acceptingEmptyRecord: false)
  }

  /// Enable wrote an empty record when there was no status line, and Repair wrote the same one when
  /// it lost it. Either way an unedited wrapper prints nothing, so removing it changes nothing on
  /// screen.
  private func isEmptyRecordWithOriginalWrapper(_ record: [String: Any]) throws -> Bool {
    let empty: [String: Any] = [
      "version": 1, "priorStatusLine": NSNull(), "installedStatusLine": installed,
    ]
    return try equalJSON(record, empty) && readFile(wrapperURL) == wrapperData
  }

  private func disconnect(acceptingEmptyRecord: Bool) throws {
    defer { refreshState() }
    let original = try installedSettings()
    let record = try readMetadata()
    var settings = original
    if try acceptingEmptyRecord && isEmptyRecordWithOriginalWrapper(record) {
      settings["statusLine"] = nil
    } else {
      settings["statusLine"] = try priorStatusLine(record)
    }
    // Disconnect only. Running Claude processes may still use these files, and neither the cache
    // nor scratch contents have an ownership marker. Retain the record for rollback too.
    try writeJSON(settings, to: settingsURL, permissions: settingsPermissions()) {
      try beforeRestore()
      guard equalJSON(try readMetadata(), record),
        equalJSON(try installedSettings(), original)
      else { throw BridgeError.settingChanged }
    }
  }

  private var installedCommand: String { shellQuote(wrapperURL.path) }
  private var installed: [String: String] { ["type": "command", "command": installedCommand] }

  private func verifyWrapper() throws {
    if let data = try readFile(wrapperURL), data != wrapperData { throw BridgeError.unsafeFile }
  }

  private var wrapperData: Data {
    let cache = shellQuote(cacheURL.path)
    let metadata = shellQuote(metadataURL.path)
    let scratch = shellQuote(scratchDirectoryURL.path)
    let script = """
      #!/bin/sh
      set -u
      umask 077
      scratch_dir=\(scratch)
      cache_file=\(cache)
      metadata_file=\(metadata)
      /bin/mkdir -p "$scratch_dir" || exit $?
      input_file="$scratch_dir/input.$$"
      cache_tmp="$scratch_dir/rate-limits.$$"
      cleanup() { /bin/rm -f "$input_file" "$cache_tmp"; }
      trap cleanup EXIT HUP INT TERM
      /bin/cat > "$input_file" || exit $?
      if /usr/bin/plutil -extract rate_limits json -o "$cache_tmp" "$input_file" 2>/dev/null; then
        /bin/chmod 600 "$cache_tmp" || exit $?
        /bin/mv -f "$cache_tmp" "$cache_file" || exit $?
      fi
      prior=$(/usr/bin/plutil -extract priorStatusLine.command raw -o - "$metadata_file" 2>/dev/null) || exit 0
      /bin/sh -c "$prior" < "$input_file"
      exit $?
      """
    return Data(script.utf8)
  }

  private func checkDirectory(_ url: URL) throws {
    var info = stat()
    if lstat(url.path, &info) != 0 {
      if errno == ENOENT { return }
      throw BridgeError.unsafeFile
    }
    guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
      throw BridgeError.unsafeFile
    }
  }

  private func readSettingsAllowingMissing() throws -> [String: Any] {
    let data: Data
    do {
      guard let contents = try readFile(settingsURL) else { return [:] }
      data = contents
    } catch {
      throw BridgeError.unsafeSettings
    }
    return try decodeObject(data)
  }

  private func readFile(_ url: URL) throws -> Data? {
    try checkDirectory(url.deletingLastPathComponent())
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
      if errno == ENOENT { return nil }
      throw BridgeError.unsafeFile
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid()
    else { throw BridgeError.unsafeFile }
    return try handle.readToEnd() ?? Data()
  }

  private func readMetadata() throws -> [String: Any] {
    guard let data = try readFile(metadataURL), let record = try? decodeObject(data) else {
      throw BridgeError.missingMetadata
    }
    return record
  }

  private func decodeObject(_ data: Data) throws -> [String: Any] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw BridgeError.invalidSettings
    }
    return object
  }

  /// The status line a record says Workroom replaced. Enable and Repair both wrote null, so only a
  /// saved command is certain.
  private func priorStatusLine(_ record: [String: Any]) throws -> [String: Any] {
    guard record.count == 3, let version = record["version"], equalJSON(version, 1),
      let saved = record["installedStatusLine"], equalJSON(saved, installed),
      let prior = record["priorStatusLine"] as? [String: Any],
      prior["type"] as? String == "command", let command = prior["command"] as? String,
      !command.isEmpty, command != installedCommand
    else { throw BridgeError.missingMetadata }
    return prior
  }

  private func writeJSON(
    _ object: Any, to url: URL, permissions: Int, validate: () throws -> Void = {}
  ) throws {
    guard JSONSerialization.isValidJSONObject(object) else { throw BridgeError.invalidSettings }
    let data = try JSONSerialization.data(
      withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try writeFile(data, to: url, permissions: permissions, validate: validate)
  }

  /// Set permissions on the staged inode. Nothing fallible follows replacement of the user's file.
  private func writeFile(
    _ data: Data, to url: URL, permissions: Int, validate: () throws -> Void
  ) throws {
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID())")
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var committed = false
    defer {
      if !committed { unlink(temporary.path) }
      try? handle.close()
    }
    try handle.write(contentsOf: data)
    guard fchmod(fd, mode_t(permissions)) == 0 else { throw CocoaError(.fileWriteUnknown) }
    try validate()
    guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    committed = true
  }

  private func settingsPermissions() -> Int {
    let attributes = try? fileManager.attributesOfItem(atPath: settingsURL.path)
    return (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
  }

  private func equalJSON(_ lhs: Any, _ rhs: Any) -> Bool {
    guard JSONSerialization.isValidJSONObject([lhs]), JSONSerialization.isValidJSONObject([rhs]),
      let left = try? JSONSerialization.data(withJSONObject: [lhs], options: [.sortedKeys]),
      let right = try? JSONSerialization.data(withJSONObject: [rhs], options: [.sortedKeys])
    else { return false }
    return left == right
  }

  private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
