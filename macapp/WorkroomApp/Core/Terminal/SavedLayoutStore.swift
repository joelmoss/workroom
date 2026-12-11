import Foundation
import OSLog

/// Reads and writes the saved session (issue #46) — the file behind `SavedLayout`.
///
/// **Every operation is best-effort.** The app must behave identically with the file absent, empty,
/// unreadable, or corrupt: a session that fails to load is a launch with no restore, never an error
/// the user sees. Failures log and are swallowed.
///
/// The URL is injectable so unit tests point at a temp directory — which also keeps the whole
/// feature clear of `Defaults`, and therefore clear of the single-writer rule parallel test workers
/// impose on a shared UserDefaults domain (`SharedPrefDefaultsTests`).
// `@unchecked Sendable`: the write queue reads only `let`s (`url`, `fileManager`, `logger`);
// `writesDisabled`, the one var, is set and read on the caller's side.
final class SavedLayoutStore: @unchecked Sendable {
  /// Where the file lives, **scoped by bundle id**.
  ///
  /// The scoping is mandatory, not tidiness: all three identities (Workroom, Workroom Dev, Workroom
  /// Nightly) share `Application Support/Workroom/`, so an unscoped path would let a Dev run's
  /// fixture temp-dir workrooms be restored into the release build. UserDefaults gets that separation
  /// free from the bundle id; a file has to buy it back — `GhosttyApp.defaultThemeConfigURL` is the
  /// same fix for the generated terminal config, which used to be one file for all three.
  ///
  /// A missing bundle id falls back to an obviously-scoped name rather than the release id, the same
  /// way `UnrecognizedToolUsage.defaultURL` and `GhosttyApp.defaultThemeConfigURL` do. It used to
  /// fall back to `com.developwithstyle.workroom` itself, which is the one outcome the scoping above
  /// exists to prevent: an oddly-configured process with no bundle id would restore and then
  /// overwrite the SHIPPED app's session — its windows, its panes, its selection — instead of
  /// landing somewhere obviously not the user's.
  static func defaultURL(
    bundleID: String? = Bundle.main.bundleIdentifier,
    fileManager: FileManager = .default
  ) -> URL {
    let root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Workroom", isDirectory: true)
      .appendingPathComponent(bundleID ?? "unknown-bundle", isDirectory: true)
    return root.appendingPathComponent("session.json")
  }

  /// The store production and the UI tests should use.
  ///
  /// In fixture mode this is a **no-op unless a test names a file**. The path is bundle-id scoped, so
  /// a fixture launch would otherwise write over the developer's own `Workroom Dev` session — and the
  /// fixture's temp-directory workrooms would then be restored into a real launch.
  static func forCurrentEnvironment() -> SavedLayoutStore {
    let underXCTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    #if DEBUG
      return forEnvironment(
        underXCTest: underXCTest, fixtureActive: AppEnvironment.current.isFixture,
        sessionFilePath: UITestFixture.sessionFilePath)
    #else
      return forEnvironment(underXCTest: underXCTest, fixtureActive: false, sessionFilePath: nil)
    #endif
  }

  /// `forCurrentEnvironment`'s decision, with its inputs passed in so a unit test can pin every
  /// branch without the store ever pointing at a real session file.
  static func forEnvironment(underXCTest: Bool, fixtureActive: Bool, sessionFilePath: String?)
    -> SavedLayoutStore
  {
    // Unit tests inject their own store, but `AppStore.markSessionDirty` reaches the SHARED
    // coordinator — so without this a `make app-test` run writes the developer's own `Workroom Dev`
    // session file and scrollback sidecars as a side effect of exercising tab mutations. Same
    // isolation the app already applies in `WorkroomApp.init` and `AppStore`'s init.
    if underXCTest, sessionFilePath == nil {
      return SavedLayoutStore(url: SavedLayoutStore.defaultURL(), isDisabled: true)
    }
    guard fixtureActive else { return SavedLayoutStore() }
    guard let sessionFilePath else {
      return SavedLayoutStore(url: SavedLayoutStore.defaultURL(), isDisabled: true)
    }
    return SavedLayoutStore(url: URL(fileURLWithPath: sessionFilePath))
  }

  let url: URL
  /// A disabled store reads nothing and writes nothing — fixture mode without a named session file.
  let isDisabled: Bool
  /// Where an undecodable file is moved once, so a bug report has something to attach instead of the
  /// evidence being deleted.
  var quarantineURL: URL {
    url.deletingLastPathComponent().appendingPathComponent("session.corrupt.json")
  }

  /// True once a file written by a NEWER schema has been read. Every write is then refused for the
  /// rest of the run — otherwise this build silently destroys a session it could not understand, and
  /// three build identities ship side by side, so that rollback is a real path rather than a
  /// hypothetical one.
  private(set) var writesDisabled = false

  private let fileManager: FileManager
  private let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "session")
  /// Encoding and the write happen here so neither runs on the main actor; only the capture does.
  private let queue = DispatchQueue(
    label: "com.developwithstyle.workroom.session", qos: .utility)

  init(
    url: URL = SavedLayoutStore.defaultURL(), fileManager: FileManager = .default,
    isDisabled: Bool = false
  ) {
    self.url = url
    self.fileManager = fileManager
    self.isDisabled = isDisabled
  }

  // MARK: Read

  enum ReadOutcome: Equatable {
    /// Nothing usable — a fresh install, an unreadable file, or one this build cannot decode. The
    /// caller falls back to its cold-start path.
    case none
    case restored(SessionFile, SessionSanitizeReport)
    /// Written by a newer build: restore nothing, and `writesDisabled` is now true.
    case newerSchema

    static func == (lhs: ReadOutcome, rhs: ReadOutcome) -> Bool {
      switch (lhs, rhs) {
      case (.none, .none), (.newerSchema, .newerSchema): return true
      case (.restored(let lf, let lr), .restored(let rf, let rr)):
        return lf.windows == rf.windows && lf.schemaVersion == rf.schemaVersion && lr == rr
      default: return false
      }
    }
  }

  func read() -> ReadOutcome {
    let interval = LaunchSignposts.begin("Read saved session")
    defer { LaunchSignposts.end("Read saved session", interval) }
    guard !isDisabled, fileManager.fileExists(atPath: url.path) else { return .none }

    // Refused BEFORE decoding: the element caps in `SessionLimits` bound how many things a file
    // describes, not how many bytes one of them spends.
    if let size = try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int,
      size > SessionLimits.maxFileBytes
    {
      logger.error("session file is \(size) bytes, over the limit — quarantining")
      quarantine()
      return .none
    }

    guard let data = try? Data(contentsOf: url) else {
      logger.error("session file unreadable")
      return .none
    }
    guard !data.isEmpty else { return .none }

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let file = try? decoder.decode(SessionFile.self, from: data) else {
      logger.error("session file could not be decoded — quarantining")
      quarantine()
      return .none
    }

    switch file.compatibility {
    case .newer:
      let message =
        "session file schema \(file.schemaVersion) is newer than "
        + "\(SessionFile.currentSchemaVersion) — not restoring, writes disabled for this run"
      logger.notice("\(message, privacy: .public)")
      writesDisabled = true
      return .newerSchema
    case .unreadable:
      logger.notice("session file schema \(file.schemaVersion) has no migration — discarding")
      return .none
    case .current:
      break
    }

    let (sanitized, report) = file.sanitized()
    if !report.isEmpty {
      logger.notice("session file dropped entries — \(report.summary, privacy: .public)")
    }
    // A file whose windows all dropped is not a session, unless it keeps the Quick Terminal's
    // panel, which is restored alone. Saying so lets the caller take its cold-start fallback
    // instead of launching emptier than deleting the file would have.
    guard !sanitized.windows.isEmpty || sanitized.quickTerminal != nil else { return .none }
    return .restored(sanitized, report)
  }

  /// The recent files the session file keeps (#903), whether or not it has a window to restore:
  /// a session saved with every window closed still keeps them. Nil when there is no file this
  /// build can read. Unlike `read()`, it never quarantines a file it can't decode; `read()` does.
  func readRecentFiles() -> [RecentFilesEntry]? {
    guard !isDisabled, let data = fileManager.contents(atPath: url.path), !data.isEmpty else {
      return nil
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let file = try? decoder.decode(SessionFile.self, from: data),
      file.compatibility == .current
    else { return nil }
    return file.sanitized().0.recentFiles
  }

  // MARK: Write

  /// Persist off the main actor. Coalescing is the caller's job (see `AppStore+SavedLayout`).
  ///
  /// `completion` reports on the main actor whether the bytes actually reached disk. The caller needs
  /// it: it gates a write on "did this change since last time?", and treating a failed write as
  /// written would suppress every retry of the same state until something else changed.
  func write(_ file: SessionFile, completion: (@MainActor (Bool) -> Void)? = nil) {
    guard !isDisabled, !writesDisabled else {
      if let completion {
        DispatchQueue.main.async { MainActor.assumeIsolated { completion(false) } }
      }
      return
    }
    queue.async { [weak self] in
      let ok = self?.persist(file) ?? false
      guard let completion else { return }
      DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } }
    }
  }

  /// Persist before returning — the quit path, where the process may not survive long enough for an
  /// async write to land.
  @discardableResult
  func writeSynchronously(_ file: SessionFile) -> Bool {
    guard !isDisabled, !writesDisabled else { return false }
    return queue.sync { self.persist(file) }
  }

  func clear() {
    guard !isDisabled else { return }
    queue.sync { try? self.fileManager.removeItem(at: self.url) }
  }

  @discardableResult
  private func persist(_ file: SessionFile) -> Bool {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    // Readable and diff-stable on purpose: "delete this file and relaunch" is a support instruction
    // a user can follow, and the file is something a bug report can usefully attach.
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

    guard let data = try? encoder.encode(file) else {
      logger.error("session snapshot could not be encoded")
      return false
    }
    do {
      // `Data.write(.atomic)` does NOT create intermediate directories, and the bundle-id
      // subdirectory does not exist on a first run — without this every write fails silently.
      try fileManager.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      // Atomic: a reader sees the complete old document or the complete new one, never a partial
      // write from a process that died mid-save. Readable by this user alone, from its first byte:
      // a tab's resume record (#824) can hold secrets in its arguments. The rename replaces the
      // old file, so one an older build wrote with the umask's mode is tightened too.
      try Self.writePrivately(data, to: url)
      return true
    } catch {
      logger.error("session snapshot could not be written: \(error.localizedDescription)")
      return false
    }
  }

  /// `data` at `destination` through a sibling made `0600` with `O_EXCL` and renamed over it, so
  /// no other user can read it at any point, and a reader sees the old file or the new one whole.
  private static func writePrivately(_ data: Data, to destination: URL) throws {
    let temporary = destination.deletingLastPathComponent()
      .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      try handle.write(contentsOf: data)
      try handle.close()
    } catch {
      try? handle.close()
      unlink(temporary.path)
      throw error
    }
    guard rename(temporary.path, destination.path) == 0 else {
      let code = POSIXErrorCode(rawValue: errno) ?? .EIO
      unlink(temporary.path)
      throw POSIXError(code)
    }
  }

  /// Move a file this build cannot read aside — once. A prior quarantine is replaced rather than
  /// accumulating; the newest failure is the useful one. It is this user's alone, as the file was
  /// meant to be: it can hold tabs' resume records (#824).
  private func quarantine() {
    try? fileManager.removeItem(at: quarantineURL)
    do {
      try fileManager.moveItem(at: url, to: quarantineURL)
      try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: quarantineURL.path)
    } catch {
      // If it cannot even be moved, delete it — leaving it in place would fail the same way on
      // every launch forever.
      try? fileManager.removeItem(at: url)
    }
  }
}
