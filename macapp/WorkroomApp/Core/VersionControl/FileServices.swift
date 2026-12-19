import DaemonConnection
import Darwin
import Foundation
import WorkroomSystem
import WorkroomVCS

/// The local, in-process implementation: what each file operation was before the daemon, and what a
/// local host still uses when its running daemon predates the File service.
struct NativeFileProvider: FileProviding {
  let context: FileContext
  var runner: StatusCommandRunning = StatusCommandRunner()

  func list() async throws -> CommandResult {
    let command = FileListing.command
    let result = await runner.run(
      command.executable, command.args, in: context.location.path, timeout: FileListing.timeout)
    if result.stdoutTruncated { throw FileServiceError.listingTruncated }
    guard result.exitCode == 0, !result.timedOut else { return result }
    // The tracked files deleted from the working tree, which `--cached` still names: the daemon's
    // `without_deleted`, which this must stay in step with (#902).
    let deleted = FileListing.deletedCommand
    let gone = await runner.run(
      deleted.executable, deleted.args, in: context.location.path, timeout: FileListing.timeout)
    guard gone.exitCode == 0, !gone.timedOut, !gone.stdoutTruncated else { return result }
    return CommandResult(
      stdout: FileListing.without(deleted: gone.stdout, in: result.stdout), stderr: result.stderr,
      exitCode: result.exitCode, timedOut: result.timedOut, signaled: result.signaled)
  }

  func listIgnored() async throws -> CommandResult {
    let command = FileListing.ignoredCommand
    let result = await runner.run(
      command.executable, command.args, in: context.location.path, timeout: FileListing.timeout)
    if result.stdoutTruncated { throw FileServiceError.listingTruncated }
    return result
  }

  func listDirectory(path: String) async throws -> [FileDirectoryEntry] {
    let root = context.location.path
    return try await runBlocking { try Self.readDirectory(root: root, relative: path) }
  }

  /// The most entries a folder listing answers with: `MAX_DIRECTORY_ENTRIES` in the daemon's
  /// `file.rs`. A folder holding more is `.listingTruncated`, never cut short.
  static let maxDirectoryEntries = 20_000

  /// One level of the folder at `relative` under `root`, sorted by name: the daemon's
  /// `read_directory`, which this must stay in step with. Links on the way and at the leaf are
  /// followed, and the DESCRIPTOR must lie under the root and not be the root itself, as
  /// `readVerified` checks a file under `.followWithinRoot`. Each link entry says where it leads.
  static func readDirectory(
    root: String, relative: String, limit: Int = maxDirectoryEntries
  ) throws -> [FileDirectoryEntry] {
    let relative = relative.hasSuffix("/") ? String(relative.dropLast()) : relative
    guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0"),
      !relative.split(separator: "/", omittingEmptySubsequences: false)
        .contains(where: { $0 == "." || $0 == ".." })
    else { throw FileServiceError.failed("Invalid relative folder path.") }
    guard let realRoot = realPath(root) else { throw FileServiceError.notFound(root) }
    let path = (root as NSString).appendingPathComponent(relative)
    let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
      switch errno {
      case ENOTDIR: throw FileServiceError.refused("not a folder")
      // A loop of links.
      case ELOOP: throw FileServiceError.refused("symbolic link")
      case ENOENT: throw FileServiceError.notFound(relative)
      default: throw FileServiceError.failed(String(cString: strerror(errno)))
      }
    }
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else {
      let message = String(cString: strerror(errno))
      close(descriptor)
      throw FileServiceError.failed(message)
    }
    let rootComponents = URL(fileURLWithPath: realRoot).pathComponents
    let folder = String(cString: buffer)
    let components = URL(fileURLWithPath: folder).pathComponents
    guard Array(components.prefix(rootComponents.count)) == rootComponents else {
      close(descriptor)
      throw FileServiceError.refused("outside the repository root")
    }
    guard components.count > rootComponents.count else {
      close(descriptor)
      throw FileServiceError.refused("the repository root itself")
    }
    // `fdopendir` takes the descriptor over; `closedir` closes it.
    guard let stream = fdopendir(descriptor) else {
      let message = String(cString: strerror(errno))
      close(descriptor)
      throw FileServiceError.failed(message)
    }
    defer { closedir(stream) }
    var entries: [FileDirectoryEntry] = []
    while let entry = readdir(stream) {
      let name = withUnsafePointer(to: &entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
      }
      if name == "." || name == ".." { continue }
      var type = Int32(entry.pointee.d_type)
      if type == DT_UNKNOWN {
        var info = Darwin.stat()
        if fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
          switch info.st_mode & S_IFMT {
          case S_IFDIR: type = DT_DIR
          case S_IFLNK: type = DT_LNK
          default: break
          }
        }
      }
      guard entries.count < limit else { throw FileServiceError.listingTruncated }
      if type == DT_LNK {
        let (link, isDirectory) = whereLinkLeads(
          (folder as NSString).appendingPathComponent(name), realRoot: rootComponents)
        entries.append(FileDirectoryEntry(name: name, directory: isDirectory, link: link))
      } else {
        entries.append(FileDirectoryEntry(name: name, directory: type == DT_DIR))
      }
    }
    return entries.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
  }

  /// Where the link at `path` leads, and whether it opens as a folder: the daemon's
  /// `where_link_leads`. Only a folder inside the root, other than the root itself, does.
  private static func whereLinkLeads(_ path: String, realRoot: [String]) -> (FileLink, Bool) {
    let text = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
    guard let resolved = realPath(path) else {
      return (FileLink(kind: .broken, target: text), false)
    }
    let components = URL(fileURLWithPath: resolved).pathComponents
    guard components.count > realRoot.count, Array(components.prefix(realRoot.count)) == realRoot
    else { return (FileLink(kind: .outside, target: text), false) }
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory)
    let target = components.dropFirst(realRoot.count).joined(separator: "/")
    return (FileLink(kind: .inside, target: target), exists && isDirectory.boolValue)
  }

  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    let root = context.location.path
    return try await runBlocking {
      try Self.readVerified(root: root, relative: path, symlinks: symlinks, maxBytes: maxBytes)
    }
  }

  /// A file tab's read when this Mac's daemon can't be reached: the bytes, and whether the daemon
  /// would write the file, judged as its `read` judges it (`.git`, then the file, then its folder:
  /// the save's rename needs the folder). Saving still needs the daemon (ADR 0088).
  func readContents(path: String, maxBytes: Int) async throws -> FileContents {
    let root = context.location.path
    return try await runBlocking {
      let data = try Self.readVerified(
        root: root, relative: path, symlinks: .follow, maxBytes: maxBytes)
      return FileContents(data: data, access: Self.access(root: root, relative: path))
    }
  }

  /// Whether the daemon would write `relative` under `root`: the daemon's `unwritable` rule.
  static func access(root: String, relative: String) -> FileAccess {
    let path = (root as NSString).appendingPathComponent(relative)
    guard let real = realPath(path), let realRoot = realPath(root) else { return .writable }
    let rootComponents = URL(fileURLWithPath: realRoot).pathComponents
    let components = URL(fileURLWithPath: real).pathComponents
    guard Array(components.prefix(rootComponents.count)) == rootComponents else {
      return .readOnly(.outsideWorkroom)
    }
    let inside = components.dropFirst(rootComponents.count)
    if inside.contains(where: { $0.lowercased() == ".git" }) { return .readOnly(.gitDirectory) }
    if Darwin.access(real, W_OK) != 0 { return .readOnly(.filePermission) }
    if Darwin.access((real as NSString).deletingLastPathComponent, W_OK) != 0 {
      return .readOnly(.folderPermission)
    }
    return .writable
  }

  /// Only a remote pane resolves on the host; a local pane's ⌘-click has this Mac's filesystem.
  ///
  /// ponytail: unimplemented natively, since nothing local calls it. Port the daemon's
  /// `resolve_path` here if a local caller ever needs it.
  func resolve(path: String) async throws -> String {
    throw FileServiceError.failed("Resolving a path is only done on a remote host.")
  }

  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  { nil }

  /// Read one regular file under `root`, verifying the DESCRIPTOR rather than the path.
  ///
  /// The workroomd's `read_file` does the same thing on its side and this must stay in step with it:
  /// `DaemonFileIntegrationTests.assertContainmentMatrix` runs one matrix against both. Checking a path
  /// and then opening it
  /// leaves a window where the path is swapped for a link out of the root, and a plain open of a FIFO
  /// blocks forever — the two things the old client-side `isContained`/`readWorkingFile` could not
  /// prevent. So: open first and non-blocking, then ask the kernel what was opened.
  static func readVerified(
    root: String, relative: String, symlinks: FileSymlinkPolicy, maxBytes: Int
  ) throws -> Data {
    guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0"),
      !relative.split(separator: "/", omittingEmptySubsequences: false)
        .contains(where: { $0 == "." || $0 == ".." })
    else { throw FileServiceError.failed("Invalid relative file path.") }
    guard let realRoot = realPath(root) else { throw FileServiceError.notFound(root) }

    // `O_NOCTTY`: a committed link can point at a tty, and opening one without it can make it this
    // process's controlling terminal. The descriptor check refuses it afterwards, but the open has
    // already happened.
    var flags = O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC
    if symlinks == .refuse { flags |= O_NOFOLLOW }
    let descriptor = open((root as NSString).appendingPathComponent(relative), flags)
    guard descriptor >= 0 else {
      switch errno {
      case ELOOP where symlinks == .refuse: throw FileServiceError.refused("symbolic link")
      case ENOENT, ENOTDIR: throw FileServiceError.notFound(relative)
      default: throw FileServiceError.failed(String(cString: strerror(errno)))
      }
    }
    defer { close(descriptor) }

    // What the kernel says this descriptor IS, not what the string we opened resolves to now.
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else {
      throw FileServiceError.failed(String(cString: strerror(errno)))
    }
    let real = String(cString: buffer)
    // Compared by path COMPONENT, so `/a/bc` is not inside `/a/b`.
    let rootComponents = URL(fileURLWithPath: realRoot).pathComponents
    let components = URL(fileURLWithPath: real).pathComponents
    let inside =
      components.count >= rootComponents.count
      && Array(components.prefix(rootComponents.count)) == rootComponents
    // `.follow` (a file tab) reads a link's target wherever it is; the caller makes it read-only.
    guard inside || symlinks == .follow else {
      throw FileServiceError.refused("outside the repository root")
    }

    var info = Darwin.stat()
    guard fstat(descriptor, &info) == 0 else {
      throw FileServiceError.failed(String(cString: strerror(errno)))
    }
    guard (info.st_mode & S_IFMT) == S_IFREG else {
      throw FileServiceError.refused("not a regular file")
    }
    guard info.st_size <= maxBytes else { throw FileServiceError.tooLarge }

    // Bounded regardless of the size just checked: a file that grows between the check and the read
    // still cannot exceed `maxBytes`.
    var data = Data()
    var chunk = [UInt8](repeating: 0, count: 1 << 16)
    while true {
      let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { throw FileServiceError.failed(String(cString: strerror(errno))) }
      if count == 0 { break }
      data.append(contentsOf: chunk.prefix(count))
      if data.count > maxBytes { throw FileServiceError.tooLarge }
    }
    return data
  }

  /// `realpath(3)`. Not `URL.resolvingSymlinksInPath`, which strips a leading `/private` and so
  /// disagrees with the form `F_GETPATH` reports (`/private/var/...`).
  private static func realPath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }
}

/// What a LOCAL host uses for files when its daemon is in play: the daemon first, this process second.
///
/// A local file is readable without any daemon, so a daemon that is missing, dead, hung or too old must
/// cost the caller performance and coalescing, never the file. Listing and reading are idempotent, so
/// when the daemon fails at the TRANSPORT level (`HostConnectionError`: connection lost, request timed
/// out, budget exhausted, generation replaced, undecodable reply) the same request is simply run
/// natively. Nothing else falls back:
/// - a semantic answer from a healthy daemon (`.refused`, `.tooLarge`, `.notFound`, a truncated
///   listing, a registration or lock error) is the answer, and the native path would give the same;
/// - cancellation propagates, since retrying work its caller abandoned helps nobody.
///
/// Never used for a remote host: there is no native path to fall back to, and unavailability is an
/// explicit failure. `watch` is not retried natively here — the caller (`HostFileWatcher`) owns that
/// decision because it has to keep trying the daemon afterwards.
struct LocalFallbackFileProvider: FileProviding {
  let primary: FileProviding
  let fallback: FileProviding
  var context: FileContext { primary.context }

  func list() async throws -> CommandResult {
    do {
      return try await primary.list()
    } catch is HostConnectionError {
      return try await fallback.list()
    }
  }

  /// Also native when a daemon still running from before #901 doesn't know the method.
  func listIgnored() async throws -> CommandResult {
    do {
      return try await primary.listIgnored()
    } catch let error where Self.isTransportOrUnknownMethod(error) {
      return try await fallback.listIgnored()
    }
  }

  func listDirectory(path: String) async throws -> [FileDirectoryEntry] {
    do {
      return try await primary.listDirectory(path: path)
    } catch let error where Self.isTransportOrUnknownMethod(error) {
      return try await fallback.listDirectory(path: path)
    }
  }

  private static func isTransportOrUnknownMethod(_ error: Error) -> Bool {
    error is HostConnectionError
      || error as? FileServiceError == .failed(DaemonFileProvider.unknownMethod)
  }

  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    do {
      return try await primary.read(path: path, symlinks: symlinks, maxBytes: maxBytes)
    } catch is HostConnectionError {
      return try await fallback.read(path: path, symlinks: symlinks, maxBytes: maxBytes)
    }
  }

  func readContents(path: String, maxBytes: Int) async throws -> FileContents {
    do {
      return try await primary.readContents(path: path, maxBytes: maxBytes)
    } catch is HostConnectionError {
      return try await fallback.readContents(path: path, maxBytes: maxBytes)
    }
  }

  func checkContents(path: String, maxBytes: Int, knownSHA256: String) async throws
    -> FileContentsCheck
  {
    do {
      return try await primary.checkContents(
        path: path, maxBytes: maxBytes, knownSHA256: knownSHA256)
    } catch is HostConnectionError {
      return try await fallback.checkContents(
        path: path, maxBytes: maxBytes, knownSHA256: knownSHA256)
    }
  }

  func readConfigs(paths: [String]) async throws -> [Data?] {
    do {
      return try await primary.readConfigs(paths: paths)
    } catch is HostConnectionError {
      return try await fallback.readConfigs(paths: paths)
    }
  }

  func resolve(path: String) async throws -> String {
    do {
      return try await primary.resolve(path: path)
    } catch is HostConnectionError {
      return try await fallback.resolve(path: path)
    }
  }

  func stat(path: String) async throws -> FileStat {
    do {
      return try await primary.stat(path: path)
    } catch is HostConnectionError {
      return try await fallback.stat(path: path)
    }
  }

  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  { try await primary.watch(root: root, onEvent: onEvent) }
}

/// Stands in for a daemon that could not be obtained at all. Every call throws the same transport-level
/// error, so a `LocalFallbackFileProvider` around it runs listing and reading natively while `watch`
/// throws — which is what tells `HostFileWatcher` to watch locally for now and keep retrying the daemon,
/// where a bare `NativeFileProvider` (whose `watch` is `nil`) would read as "this host never can" and
/// stop trying.
struct UnavailableFileProvider: FileProviding {
  let context: FileContext
  let reason: String

  private var failure: HostConnectionError { .serviceUnavailable(reason) }

  func list() async throws -> CommandResult { throw failure }
  func listIgnored() async throws -> CommandResult { throw failure }
  func listDirectory(path: String) async throws -> [FileDirectoryEntry] { throw failure }
  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    throw failure
  }
  func readContents(path: String, maxBytes: Int) async throws -> FileContents { throw failure }
  func resolve(path: String) async throws -> String { throw failure }
  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  { throw failure }
}

/// A save on a host's connection, held to the lease that produced it as `HostFileProvider` is: a
/// save on a connection since replaced fails rather than going out on the new one. Never retried:
/// a write that failed part-way may already have replaced the file (ADR 0088).
struct HostFileWriter: FileWriting {
  let context: FileContext
  let service: FileWriting
  let manager: HostConnectionManager
  let lease: HostConnectionManager.Lease

  func write(
    path: String, content: Data, expecting: FileWriteGuard, base: (@Sendable () -> Data)?
  ) async throws -> FileWriteResult {
    try await manager.perform(on: lease) {
      try await service.write(path: path, content: content, expecting: expecting, base: base)
    }
  }
}

/// The Files tree's operations on a host (#902), bound to the lease as a save is. A service that
/// can't do them is `operationsUnsupported`.
extension HostFileWriter: FileOperating {
  var canOperate: Bool { (service as? FileOperating)?.canOperate ?? false }

  func createFile(path: String) async throws -> String {
    try await perform { try await $0.createFile(path: path) }
  }
  func createDirectory(path: String) async throws -> String {
    try await perform { try await $0.createDirectory(path: path) }
  }
  func rename(path: String, to: String) async throws -> String {
    try await perform { try await $0.rename(path: path, to: to) }
  }
  func duplicate(path: String) async throws -> String {
    try await perform { try await $0.duplicate(path: path) }
  }
  func delete(path: String) async throws -> String {
    try await perform { try await $0.delete(path: path) }
  }

  private func perform(_ operation: @escaping @Sendable (FileOperating) async throws -> String)
    async throws -> String
  {
    guard let operating = service as? FileOperating else {
      throw FileServiceError.operationsUnsupported
    }
    return try await manager.perform(on: lease) { try await operation(operating) }
  }
}

/// A search on a host's connection (#904), started on the lease that produced it as a watch is:
/// one asked on a connection since replaced fails rather than going out on the new one. Its
/// events end with the connection itself (`.lost`), not with the lease.
struct HostFileSearcher: FileSearching {
  let context: FileContext
  let service: FileSearching
  let manager: HostConnectionManager
  let lease: HostConnectionManager.Lease

  func search(
    _ query: FileSearchQuery, onEvent: @escaping @Sendable (FileSearchEvent) -> Void
  ) async throws -> FileSearchHandle {
    try await manager.perform(on: lease) {
      let handle = try await service.search(query, onEvent: onEvent)
      // As `HostFileProvider.watch`: `perform` drops a result that arrives after its caller was
      // cancelled or its lease ended, and the daemon's `git grep` would run on with nobody
      // holding the handle, so it is cancelled here.
      if Task.isCancelled {
        await handle.cancel()
        throw CancellationError()
      }
      return handle
    }
  }
}

/// Retains the connection generation that produced the service, like `HostRepositoryReader`: a call
/// on a lease the manager has since invalidated fails rather than running against a replaced
/// connection. Reacquiring is an explicit caller decision, never a retry.
struct HostFileProvider: FileProviding {
  let context: FileContext
  let service: FileProviding
  let manager: HostConnectionManager
  let lease: HostConnectionManager.Lease

  func list() async throws -> CommandResult {
    try await manager.perform(on: lease) { try await service.list() }
  }
  func listIgnored() async throws -> CommandResult {
    try await manager.perform(on: lease) { try await service.listIgnored() }
  }
  func listDirectory(path: String) async throws -> [FileDirectoryEntry] {
    try await manager.perform(on: lease) { try await service.listDirectory(path: path) }
  }
  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    try await manager.perform(on: lease) {
      try await service.read(path: path, symlinks: symlinks, maxBytes: maxBytes)
    }
  }
  func readContents(path: String, maxBytes: Int) async throws -> FileContents {
    try await manager.perform(on: lease) {
      try await service.readContents(path: path, maxBytes: maxBytes)
    }
  }
  func checkContents(path: String, maxBytes: Int, knownSHA256: String) async throws
    -> FileContentsCheck
  {
    try await manager.perform(on: lease) {
      try await service.checkContents(path: path, maxBytes: maxBytes, knownSHA256: knownSHA256)
    }
  }
  func readConfigs(paths: [String]) async throws -> [Data?] {
    try await manager.perform(on: lease) { try await service.readConfigs(paths: paths) }
  }
  func resolve(path: String) async throws -> String {
    try await manager.perform(on: lease) { try await service.resolve(path: path) }
  }
  func stat(path: String) async throws -> FileStat {
    try await manager.perform(on: lease) { try await service.stat(path: path) }
  }
  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  {
    try await manager.perform(on: lease) {
      let handle = try await service.watch(root: root, onEvent: onEvent)
      // `perform` discards a result that arrives after its caller was cancelled or its lease ended,
      // and this operation's own task is cancelled in exactly those cases. A subscription created
      // just before that is a daemon-side watcher nobody holds a handle to, so it is unsubscribed
      // here, where the handle still exists.
      if Task.isCancelled, let handle {
        await handle.cancel()
        throw CancellationError()
      }
      return handle
    }
  }
}
