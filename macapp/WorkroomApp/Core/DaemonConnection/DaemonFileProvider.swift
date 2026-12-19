import Compression
import DaemonConnection
import Foundation
import WorkroomSystem
import WorkroomVCS

/// `Service::File` (`0x03`) on a workroomd connection. Everything here is the wire contract of
/// `vcs/crates/workroomd/src/vcs/file.rs` and `watch.rs`; the two are kept in step by
/// `DaemonFileIntegrationTests`, which drives the real daemon binary.
struct DaemonFileProvider: FileProviding {
  /// What every daemon with a File service answers a method it doesn't know with, as `Unsupported`
  /// (`file.rs`, unchanged since the service was added). It is how the app tells a daemon that
  /// predates `resolve` (#327) from one that answered.
  static let unknownMethod = "unsupported file method"

  /// How the daemon's answer begins when a `resolve` hit its deadline (#334): a walk through a link
  /// onto a hung mount. Every candidate of the same click resolves the same prefix, so the click
  /// stops there. `RESOLVE_TIMED_OUT` in `file.rs`, whose tests pin the prefix.
  static let resolveTimedOut = "resolving timed out"
  /// The daemon timed out while opening and checking a file on a remote mount (#343).
  static let readOpenTimedOut = "opening file timed out"
  static let statTimedOut = "looking a path up timed out"

  /// The daemon's `Busy` answer to a `resolve` while too many earlier walks are still stuck (#334).
  /// A click ends on it as on a timeout: its other candidates could open through the same hung
  /// link. Pinned by the cap test in `file.rs`.
  static let resolveWalksBusy = "too many earlier resolves are still walking"

  /// A read refused because too many earlier opens are still stuck on mounts (#343).
  static let filesystemOperationsBusy = "too many earlier filesystem operations are still pending"

  let context: FileContext
  let connection: DaemonClient

  func list() async throws -> CommandResult {
    try await listing(
      DaemonFileRequest(
        method: "list", backend: "git", root: context.location.path,
        sharedRoot: context.sharedLocation?.path))
  }

  /// A daemon from before #901 answers `unknownMethod`, which the caller takes as no ignored files.
  func listIgnored() async throws -> CommandResult {
    try await listing(DaemonFileRequest(method: "list_ignored", root: context.location.path))
  }

  func listDirectory(path: String) async throws -> [FileDirectoryEntry] {
    let request = DaemonFileRequest(
      method: "list_directory", root: context.location.path, path: path)
    return try DaemonFileReply<DaemonFileDirectory>.decode(await connection.fileRequest(request))
      .entries
  }

  private func listing(_ request: DaemonFileRequest) async throws -> CommandResult {
    let listing = try DaemonFileReply<DaemonFileListing>.decode(
      await connection.fileRequest(request))
    return CommandResult(
      stdout: listing.stdout, stderr: listing.stderr, exitCode: listing.exitCode,
      timedOut: listing.timedOut, signaled: listing.signaled)
  }

  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    try await readFile(path: path, symlinks: symlinks, maxBytes: maxBytes).data
  }

  /// A file tab's read. A daemon from before version 2 says nothing of the file's access, and
  /// can't save it: its files open read-only (#896).
  func readContents(path: String, maxBytes: Int) async throws -> FileContents {
    try await readFile(path: path, symlinks: editorSymlinks, maxBytes: maxBytes)
  }

  private func readFile(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws
    -> FileContents
  {
    let reply = try await requestRead(
      path: path, symlinks: symlinks, maxBytes: maxBytes, knownSHA256: nil)
    guard case .changed(let file) = reply else {
      throw FileServiceError.failed("Malformed file reply.")
    }
    return file
  }

  func checkContents(path: String, maxBytes: Int, knownSHA256: String) async throws
    -> FileContentsCheck
  {
    guard connection.fileVersion >= DaemonFileVersion.editorReads else {
      let file = try await readContents(path: path, maxBytes: maxBytes)
      return file.checked(against: knownSHA256)
    }
    return try await requestRead(
      path: path, symlinks: editorSymlinks, maxBytes: maxBytes, knownSHA256: knownSHA256)
  }

  private var canWrite: Bool { connection.fileVersion >= DaemonFileVersion.write }

  /// A connection that can save follows a link out of the workroom, to open its target
  /// read-only; an older daemon knows only the viewer's rule.
  private var editorSymlinks: FileSymlinkPolicy { canWrite ? .follow : .followWithinRoot }

  private func requestRead(
    path: String, symlinks: FileSymlinkPolicy, maxBytes: Int, knownSHA256: String?
  ) async throws -> FileContentsCheck {
    var request = DaemonFileRequest(
      method: "read", root: context.location.path, path: path,
      symlinks: symlinks.rawValue, maxBytes: maxBytes)
    request.knownSha256 = knownSHA256
    let version = connection.fileVersion
    if version >= DaemonFileVersion.binaryPayloads {
      guard (0...DaemonFilePayload.maxBytes).contains(maxBytes) else {
        throw FileServiceError.tooLarge
      }
      request.payload = connection.host == .local ? .raw : .lz4
    }
    let reply = try await connection.fileRequest(request)
    typealias Reply = DaemonFileReply<DaemonFileContent>
    if let accepting = request.payload, let separator = reply.firstIndex(of: 0) {
      // Errors and matches have no separator, even for an empty file. An error header with
      // trailing bytes isn't a trustworthy refusal (in particular, not a missing file).
      guard let file = try? Reply.decode(reply[..<separator], expectedVersion: version) else {
        throw FileServiceError.failed("Malformed file reply.")
      }
      let bytes = try file.binary(
        reply[(separator + 1)...], accepting: accepting, maxBytes: maxBytes)
      return .changed(file.contents(bytes, canWrite: canWrite))
    }
    let file = try Reply.decode(reply, expectedVersion: request.payload == nil ? nil : version)
    if file.unchanged == true, let knownSHA256 {
      return try file.match(knownSHA256: knownSHA256, maxBytes: maxBytes)
    }
    guard request.payload == nil else { throw FileServiceError.failed("Malformed file reply.") }
    return .changed(file.contents(try file.bytes(maxBytes: maxBytes), canWrite: canWrite))
  }

  func readConfigs(paths: [String]) async throws -> [Data?] {
    guard connection.fileVersion >= DaemonFileVersion.editorReads else {
      return try await FileConfigRead.individually(paths, from: self)
    }
    try FileConfigRead.validate(paths)
    guard !paths.isEmpty else { return [] }
    var request = DaemonFileRequest(method: "read_configs", root: context.location.path)
    request.paths = paths
    let reply = try DaemonFileReply<DaemonFileConfigs>.decode(await connection.fileRequest(request))
    let completed = reply.completed ?? paths.count
    guard reply.contents.count == completed, completed <= paths.count,
      reply.contents.allSatisfy({ ($0?.count ?? 0) <= FileConfigRead.maxBytes })
    else {
      throw FileServiceError.failed("Malformed file configuration reply.")
    }
    return reply.contents
  }

  func resolve(path: String) async throws -> String {
    let request = DaemonFileRequest(method: "resolve", root: context.location.path, path: path)
    return try DaemonFileReply<DaemonFileResolved>.decode(await connection.fileRequest(request))
      .path
  }

  /// `stat` from version 4 (#906); an older daemon is probed as every provider is (the default,
  /// a one-byte read).
  func stat(path: String) async throws -> FileStat {
    guard connection.fileVersion >= DaemonFileVersion.stat else {
      do {
        _ = try await read(path: path, symlinks: .followWithinRoot, maxBytes: 1)
        return .file(size: nil)
      } catch FileServiceError.tooLarge {
        return .file(size: nil)
      } catch FileServiceError.notFound, FileServiceError.refused {
        return .missing
      }
    }
    let request = DaemonFileRequest(method: "stat", root: context.location.path, path: path)
    let stat = try DaemonFileReply<DaemonFileStat>.decode(await connection.fileRequest(request))
    switch stat.kind {
    case "file": return .file(size: stat.size, real: stat.real)
    case "directory": return .directory(real: stat.real)
    default: return .missing
    }
  }

  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  { try await connection.watch(root: root, onEvent: onEvent) }
}

private struct DaemonFileStat: Decodable {
  /// `file`, `directory` or `missing`.
  let kind: String
  var size: Int?
  /// Where the path resolves, links followed.
  var real: String?
}

private struct DaemonFileListing: Decodable {
  let stdout: String
  let stderr: String
  let exitCode: Int32
  let timedOut: Bool
  let signaled: Bool
}

private struct DaemonFileDirectory: Decodable {
  let entries: [FileDirectoryEntry]
}

private struct DaemonFileResolved: Decodable {
  let path: String
}

private struct DaemonFileConfigs: Decodable {
  let contents: [Data?]
  let completed: Int?
}

private struct DaemonFileContent: Decodable {
  let size: Int
  let content: String?
  let payload: DaemonFilePayload?
  let unchanged: Bool?
  // Version 2's (#896); a daemon from before it sends none of them.
  var sha256: String?
  var mode: UInt32?
  var writable: Bool?
  /// Why not, when `writable` is false: `git`, `file`, `folder` or `outside`.
  var unwritable: String?

  func bytes(maxBytes: Int) throws -> Data {
    guard payload == nil, unchanged != true, size <= maxBytes, let content,
      let data = Data(base64Encoded: content), data.count == size
    else { throw FileServiceError.failed("Malformed file reply.") }
    return data
  }

  func binary(_ body: Data, accepting: DaemonFilePayload, maxBytes: Int) throws -> Data {
    let malformed = FileServiceError.failed("Malformed file reply.")
    guard unchanged != true, content == nil, let payload, let sha256,
      size >= 0, size <= maxBytes, maxBytes <= DaemonFilePayload.maxBytes
    else { throw malformed }
    let bytes: Data
    switch payload {
    case .delta:
      throw malformed  // Only a write can refer to a previous revision.
    case .raw:
      guard body.count == size else { throw malformed }
      bytes = Data(body)  // Rebase the slice so a file's first byte is at index zero.
    case .lz4:
      guard accepting == .lz4, size > 0, !body.isEmpty else { throw malformed }
      // A full buffer can mean truncation. Leave one spare byte so even a valid prefix
      // with the advertised hash can't pass for the complete file.
      var output = Data(count: size + 1)
      let count = output.withUnsafeMutableBytes { destination in
        body.withUnsafeBytes { source in
          guard let dst = destination.bindMemory(to: UInt8.self).baseAddress,
            let src = source.bindMemory(to: UInt8.self).baseAddress
          else { return 0 }
          return compression_decode_buffer(
            dst, destination.count, src, source.count, nil, COMPRESSION_LZ4_RAW)
        }
      }
      guard count == size else { throw malformed }
      output.count = size
      bytes = output
    }
    guard FileContents.sha256(of: bytes) == sha256 else { throw malformed }
    return bytes
  }

  private var access: FileAccess {
    switch writable {
    case true?: .writable
    case false?: .readOnly(FileReadOnlyReason(unwritable: unwritable ?? "file"))
    case nil: .readOnly(.hostTooOld)
    }
  }

  func contents(_ bytes: Data, canWrite: Bool) -> FileContents {
    // Even a newer daemon may report write access on a version 1 connection that can't save.
    FileContents(
      data: bytes, sha256: sha256, mode: mode,
      access: canWrite ? access : .readOnly(.hostTooOld))
  }

  func match(knownSHA256: String, maxBytes: Int) throws -> FileContentsCheck {
    guard payload == nil, content == nil, size >= 0, size <= maxBytes, sha256 == knownSHA256,
      knownSHA256.utf8.count == 64,
      knownSHA256.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }),
      let mode, mode <= 0o7777, let writable,
      writable ? unwritable == nil : unwritable?.isEmpty == false
    else { throw FileServiceError.failed("Malformed unchanged file reply.") }
    return .unchanged(mode: mode, access: access)
  }
}

/// The File service's `write` (#896, ADR 0088): an atomic, hash-guarded replace on the daemon's
/// host. Only a version-2 daemon has it: an older one is `writeUnsupported`, said before anything
/// is sent.
extension DaemonFileProvider: FileWriting {
  func write(
    path: String, content: Data, expecting: FileWriteGuard, base: (@Sendable () -> Data)?
  ) async throws -> FileWriteResult {
    let version = connection.fileVersion
    guard version >= DaemonFileVersion.write else { throw FileServiceError.writeUnsupported }
    var request = DaemonFileRequest(method: "write", root: context.location.path, path: path)
    switch expecting {
    case .sha256(let hash): request.expectedSha256 = hash
    case .absent(let mode):
      guard version >= DaemonFileVersion.create else { throw FileServiceError.createUnsupported }
      request.expectAbsent = true
      request.mode = mode
    }
    do {
      return try DaemonFileReply<FileWriteResult>.decode(
        await connection.fileRequest(request, writeContent: content, writeBase: base))
    } catch FileServiceError.busy(let detail)
      where version < 7 && detail == "too many reads in flight"
    {
      // Older daemons used this exact Busy diagnostic for pre-dispatch slot refusal.
      throw FileServiceError.writeSlotBusy(detail)
    }
  }
}

/// The Files tree's operations (#902): File service version 5. An older daemon is
/// `operationsUnsupported`, said before anything is sent.
extension DaemonFileProvider: FileOperating {
  var canOperate: Bool { connection.fileVersion >= DaemonFileVersion.operations }

  func createFile(path: String) async throws -> String {
    try await operation("create_file", path: path)
  }

  func createDirectory(path: String) async throws -> String {
    try await operation("create_directory", path: path)
  }

  func rename(path: String, to: String) async throws -> String {
    try await operation("rename", path: path, to: to)
  }

  func duplicate(path: String) async throws -> String {
    try await operation("duplicate", path: path, timeout: Self.folderOperationTimeout)
  }

  func delete(path: String) async throws -> String {
    try await operation("delete", path: path, timeout: Self.folderOperationTimeout)
  }

  /// A duplicate or delete of a big folder (a `node_modules`) copies or removes every file in it,
  /// on the daemon's request thread after its checks, so it gets longer than a read's 45s. One
  /// that outlasts even this may still finish on the host: the tree lists again either way.
  static let folderOperationTimeout: TimeInterval = 300

  private func operation(
    _ method: String, path: String, to: String? = nil, timeout: TimeInterval = 45
  ) async throws -> String {
    guard canOperate else {
      throw FileServiceError.operationsUnsupported
    }
    var request = DaemonFileRequest(method: method, root: context.location.path, path: path)
    request.to = to
    return try DaemonFileReply<DaemonFileResolved>.decode(
      await connection.fileRequest(request, timeout: timeout)
    ).path
  }
}

/// The File service's `search` (#904): `git grep` on the daemon's host, its results streamed as
/// events. Only a version-9 daemon has it: an older one is `searchUnsupported`, said before
/// anything is sent, as a save on a daemon too old to write is. There is no native fallback, even
/// on this Mac (ADR 0088's rule for saves).
extension DaemonFileProvider: FileSearching {
  func search(
    _ query: FileSearchQuery, onEvent: @escaping @Sendable (FileSearchEvent) -> Void
  ) async throws -> FileSearchHandle {
    guard connection.fileVersion >= DaemonFileVersion.search else {
      throw FileServiceError.searchUnsupported
    }
    return try await connection.search(
      root: context.location.path, query: query, onEvent: onEvent)
  }
}
