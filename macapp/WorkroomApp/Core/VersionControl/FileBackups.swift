import Foundation
import WorkroomVCS

/// A dirty buffer's backup (#899, `CONTEXT.md`): its text and what a save of it needs, kept on
/// this Mac so a crash, a force quit, an update relaunch, a logout or a restart doesn't lose it.
struct FileBackup: Codable, Equatable, Sendable {
  /// The format this build writes. A file of any other format, or one that doesn't decode, isn't
  /// one of ours: nothing reads it or removes it.
  static let currentFormat = 1

  var format = currentFormat
  /// The file, as its `FileDocuments.Key` names it.
  let directory: String
  let path: String
  /// The host and the path there, for a workroom on a remote host; nil here.
  let hostID: UUID?
  let hostPath: String?
  /// The buffer's text.
  let text: String
  /// The hash of the file the text was edited from: a save's guard.
  let baseSHA256: String
  let byteOrderMark: Bool
  /// The file's permission bits, for a save that creates it again.
  let mode: UInt32?
  /// The file was deleted on disk while the buffer was dirty.
  let deleted: Bool
  let savedAt: Date

  init(
    key: FileDocuments.Key, text: String, baseSHA256: String, byteOrderMark: Bool, mode: UInt32?,
    deleted: Bool, savedAt: Date = Date()
  ) {
    directory = key.directory
    path = key.path
    if let location = key.location, case .remote(let id) = location.host {
      hostID = id
      hostPath = location.path
    } else {
      hostID = nil
      hostPath = nil
    }
    self.text = text
    self.baseSHA256 = baseSHA256
    self.byteOrderMark = byteOrderMark
    self.mode = mode
    self.deleted = deleted
    self.savedAt = savedAt
  }

  /// The buffer it is of; nil for a host path a location can't be made from.
  var key: FileDocuments.Key? {
    guard let hostID else { return .init(directory: directory, path: path, location: nil) }
    guard let hostPath, let location = try? RepositoryLocation.remote(host: hostID, path: hostPath)
    else { return nil }
    return .init(directory: directory, path: path, location: location)
  }
}

/// The folder of backups (#899): one file per buffer, named by a hash of its key, written
/// atomically and readable only by the user. Writes and removals run in order on a queue of their
/// own, off the main thread; `flush` waits for them.
final class FileBackupStore: @unchecked Sendable {
  let folder: URL
  private let queue = DispatchQueue(label: "com.workroom.file-backups", qos: .utility)
  private let lock = NSLock()
  /// The backups whose last write failed, by file name.
  private var failed: Set<String> = []

  init(folder: URL) {
    self.folder = folder
  }

  /// The app's own folder: Application Support, scoped by bundle id as the saved layout is, so
  /// Workroom, Workroom Dev and Nightly each keep their own.
  static func defaultFolder(bundleID: String? = Bundle.main.bundleIdentifier) -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Workroom", isDirectory: true)
      .appendingPathComponent(bundleID ?? "unknown-bundle", isDirectory: true)
      .appendingPathComponent("FileBackups", isDirectory: true)
  }

  /// The store the app uses: none under unit tests (each test makes its own), the fixture's own
  /// folder in a UI-test fixture launch, and Application Support otherwise.
  static let forCurrentEnvironment: FileBackupStore? = {
    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
    #if DEBUG
      if AppEnvironment.current.isFixture {
        return UITestFixture.backupsFolder.map { FileBackupStore(folder: $0) }
      }
    #endif
    return FileBackupStore(folder: defaultFolder())
  }()

  nonisolated static func fileName(for key: FileDocuments.Key) -> String {
    let host: String =
      if let location = key.location, case .remote(let id) = location.host {
        id.uuidString + "\0" + location.path
      } else { "" }
    let identity = [key.directory, key.path, host].joined(separator: "\0")
    return FileContents.sha256(of: Data(identity.utf8)) + ".json"
  }

  /// Writes `backup` over the buffer's last one, after every write and removal asked for before.
  func write(_ backup: FileBackup) {
    guard let key = backup.key else { return }
    let name = Self.fileName(for: key)
    queue.async { [self] in
      let ok = (try? writeNow(backup, name: name)) != nil
      lock.withLock {
        if ok { failed.remove(name) } else { failed.insert(name) }
      }
    }
  }

  /// Removes the buffer's backup, if it has one.
  func remove(_ key: FileDocuments.Key) {
    let name = Self.fileName(for: key)
    queue.async { [self] in
      try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
      lock.withLock { _ = failed.remove(name) }
    }
  }

  /// Waits for every write and removal asked for so far. False when a backup's last write failed:
  /// a quit that counts on backups asks instead (ADR 0090).
  func flush() -> Bool {
    queue.sync {}
    return lock.withLock { failed.isEmpty }
  }

  /// Every backup in the folder, in this build's format. Blocks: call it off the main thread.
  func load() -> [FileBackup] {
    queue.sync {
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      return names.filter { $0.hasSuffix(".json") }.sorted().compactMap { name in
        let url = folder.appendingPathComponent(name)
        // Never followed: a link or anything else that isn't a plain file is no backup.
        guard
          let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          attributes[.type] as? FileAttributeType == .typeRegular,
          let data = try? Data(contentsOf: url),
          let backup = try? decoder.decode(FileBackup.self, from: data),
          backup.format == FileBackup.currentFormat,
          let key = backup.key, Self.fileName(for: key) == name
        else { return nil }
        return backup
      }
    }
  }

  private func writeNow(_ backup: FileBackup, name: String) throws {
    let manager = FileManager.default
    if !manager.fileExists(atPath: folder.path) {
      try manager.createDirectory(
        at: folder, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      var url = folder
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try url.setResourceValues(values)
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(backup)
    let temporary = folder.appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
    guard
      manager.createFile(
        atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
    else { throw CocoaError(.fileWriteUnknown) }
    guard rename(temporary.path, folder.appendingPathComponent(name).path) == 0 else {
      try? manager.removeItem(at: temporary)
      throw CocoaError(.fileWriteUnknown)
    }
  }
}
