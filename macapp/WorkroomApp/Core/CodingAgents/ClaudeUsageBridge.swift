import AppKit
import Combine
import CryptoKit
import Foundation

@MainActor
final class ClaudeUsageBridge: ObservableObject {
  /// The app's one bridge — see `CodingAgentUsageMonitor.shared` for why a named instance exists.
  static let shared = ClaudeUsageBridge()

  enum State: Equatable {
    case disabled
    case enabled
    case needsRepair
  }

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
  private(set) var installedAt: Date?

  var canEnable: Bool { !nightly && state == .disabled }

  /// Both dates come from file modification times. A new Enable writes a new record, while
  /// Repair keeps it. A retained cache must be newer than the record, even after relaunch.
  static func currentSnapshot(
    _ snapshot: CodingAgentQuotaSnapshot?, installedAt: Date?
  ) -> CodingAgentQuotaSnapshot? {
    guard let installedAt else { return snapshot }
    guard let capturedAt = snapshot?.capturedAt, capturedAt > installedAt else { return nil }
    return snapshot
  }

  var recovery: Recovery {
    if nightly, installation != .none { return .shared }
    return installation
  }

  var state: State {
    switch installation {
    case .none: return .disabled
    case .removable: return .enabled
    default: return .needsRepair
    }
  }

  let settingsURL: URL
  let directoryURL: URL
  let nightly: Bool
  private var suffix = ""
  var wrapperURL: URL {
    directoryURL.appendingPathComponent("claude-status-line-bridge\(suffix).sh")
  }
  var metadataURL: URL {
    directoryURL.appendingPathComponent("claude-status-line-metadata\(suffix).json")
  }
  var cacheURL: URL { directoryURL.appendingPathComponent("claude-rate-limits.json") }
  /// Scratch space for the wrapper's per-invocation temp files, kept OUT of `directoryURL` itself.
  /// `CodingAgentUsageMonitor` watches `directoryURL` for `cacheURL` updates; every create/delete in a
  /// watched directory fires that watch, so if the wrapper's transient files lived there too, every
  /// status-line invocation (not just ones that change the cached rate limits) would trigger a
  /// refresh for as long as an agent session runs.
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
      // Stable can disconnect or reinstall the bridge without changing the shared cache.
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
    installedAt = nil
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
      selectInstallation(current["command"] as? String)
    else {
      installation = .none
      return
    }
    guard equalJSON(current, installed), (try? readMetadata()) != nil else {
      installation = .manual
      return
    }
    let attributes = try? fileManager.attributesOfItem(atPath: metadataURL.path)
    installedAt = attributes?[.modificationDate] as? Date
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

  func enable() throws {
    guard !nightly else { throw BridgeError.sharedBridge }
    var settings = try readSettingsAllowingMissing()

    let current = settings["statusLine"] as? [String: Any]
    let command = current?["command"] as? String
    if selectInstallation(command) { return try repair() }
    guard command?.contains("claude-status-line-bridge") != true else {
      throw BridgeError.settingChanged
    }

    let previous = try readFile(metadataURL)
    let modified = (try? verifyWrapper()) == nil
    let uncertain = previous.map { (try? restoration(decodeObject($0))) == nil } ?? false
    if modified || uncertain {
      // Only explicit Enable after disconnection can start a separate pair. Leave both the
      // original wrapper and its record in place for any running Claude processes.
      suffix = "-\(UUID().uuidString)"
    }
    let expected = suffix.isEmpty ? previous : nil
    try prepareDirectory()
    let original = settings
    let prior = settings["statusLine"]
    var metadata: [String: Any] = [
      "version": 2,
      "hadStatusLine": prior != nil,
      "priorStatusLine": prior ?? NSNull(),
      "installedStatusLine": installed,
    ]
    metadata["checksum"] = try checksum(metadata)
    try writeJSON(metadata, to: metadataURL, permissions: 0o600) {
      guard try readFile(metadataURL) == expected,
        equalJSON(try readSettingsAllowingMissing(), original)
      else { throw BridgeError.settingChanged }
    }
    try writeWrapper()
    settings["statusLine"] = installed
    try writeJSON(settings, to: settingsURL, permissions: settingsPermissions()) {
      guard equalJSON(try readSettingsAllowingMissing(), original) else {
        throw BridgeError.settingChanged
      }
    }
    refreshState()
  }

  func repair() throws {
    guard !nightly else { throw BridgeError.sharedBridge }
    defer { refreshState() }
    _ = try installedSettings()
    _ = try readMetadata()
    try writeWrapper()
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
    guard selectInstallation(current?["command"] as? String) else { return }
    try verifyWrapper()
    try disconnect(acceptingEmptyRecord: true)
  }

  func disable() throws {
    guard !nightly else { throw BridgeError.sharedBridge }
    try disconnect(acceptingEmptyRecord: false)
  }

  /// Version 1 wrote the same empty record when there was no status line and when Repair lost it.
  /// Either way an unedited wrapper prints nothing, so removing it changes nothing on screen.
  private func isEmptyRecordWithOriginalWrapper(_ record: [String: Any]) throws -> Bool {
    let empty: [String: Any] = [
      "version": 1, "priorStatusLine": NSNull(), "installedStatusLine": installed,
    ]
    return try equalJSON(record, empty) && readFile(wrapperURL) == wrapperData
  }

  private func disconnect(acceptingEmptyRecord: Bool) throws {
    defer { refreshState() }
    let original = try installedSettings()
    let record = try readMetadataRecord()
    var settings = original
    if try acceptingEmptyRecord && isEmptyRecordWithOriginalWrapper(record) {
      settings["statusLine"] = nil
    } else {
      settings["statusLine"] = try restoration(record).prior
    }
    // Disconnect only. Running Claude processes may still use these files, and neither the cache
    // nor scratch contents have an ownership marker. Retain the record for rollback too.
    try writeJSON(settings, to: settingsURL, permissions: settingsPermissions()) {
      try beforeRestore()
      guard equalJSON(try readMetadataRecord(), record),
        equalJSON(try installedSettings(), original)
      else { throw BridgeError.settingChanged }
    }
  }

  private var installedCommand: String { shellQuote(wrapperURL.path) }
  private var installed: [String: String] { ["type": "command", "command": installedCommand] }

  /// Reconstruct only Workroom's own paths. Never use a path supplied by settings for file I/O.
  private func selectInstallation(_ command: String?) -> Bool {
    suffix = ""
    guard let command else { return false }
    if command == installedCommand { return true }
    let candidate = String(command.dropLast(".sh'".count).suffix(36))
    guard let id = UUID(uuidString: candidate) else { return false }
    suffix = "-\(id.uuidString)"
    if command == installedCommand { return true }
    suffix = ""
    return false
  }

  private func verifyWrapper() throws {
    if let data = try readFile(wrapperURL), data != wrapperData { throw BridgeError.unsafeFile }
  }

  private func writeWrapper() throws {
    try verifyWrapper()
    if !fileManager.isExecutableFile(atPath: wrapperURL.path) {
      try writeFile(wrapperData, to: wrapperURL, permissions: 0o700) { try verifyWrapper() }
    }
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

  private func prepareDirectory() throws {
    for directory in [directoryURL, scratchDirectoryURL] {
      try checkDirectory(directory)
      try fileManager.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    let settingsDirectory = settingsURL.deletingLastPathComponent()
    try fileManager.createDirectory(at: settingsDirectory, withIntermediateDirectories: true)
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

  private func readMetadataRecord() throws -> [String: Any] {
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

  private func checksum(_ record: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
    return Data(SHA256.hash(data: data)).base64EncodedString()
  }

  private struct Restoration {
    let prior: Any?
  }

  private func readMetadata() throws -> Restoration {
    guard let record = try? readMetadataRecord() else { throw BridgeError.missingMetadata }
    return try restoration(record)
  }

  private func restoration(_ record: [String: Any]) throws -> Restoration {
    var object = record
    guard let version = object["version"], let prior = object["priorStatusLine"],
      let saved = object["installedStatusLine"], equalJSON(saved, installed)
    else { throw BridgeError.missingMetadata }
    if equalJSON(version, 1) {
      // Original installations and old Repair both wrote null. Only a saved command survives
      // that ambiguity. Never upgrade a reconstructed record to proof of absence.
      guard object.count == 3, let line = prior as? [String: Any],
        line["type"] as? String == "command", let command = line["command"] as? String,
        !command.isEmpty, command != installedCommand
      else { throw BridgeError.missingMetadata }
    } else {
      guard equalJSON(version, 2), let digest = object.removeValue(forKey: "checksum") as? String,
        object.count == 4, try checksum(object) == digest, let had = object["hadStatusLine"]
      else { throw BridgeError.missingMetadata }
      if equalJSON(had, false), prior is NSNull { return Restoration(prior: nil) }
      guard equalJSON(had, true) else { throw BridgeError.missingMetadata }
    }
    return Restoration(prior: prior)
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
