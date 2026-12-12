import Foundation
import WorkroomSystem

/// Which host holds the files, and — when the repository is registered — where its shared
/// repository lives (sent to workroomd as `shared_root`, which its File service still accepts).
/// Deliberately NOT a `RepositoryContext`: listing an unregistered directory must work too, and a
/// context only comes from a registration or a repository probe.
public struct FileContext: Hashable, Sendable {
  public let location: RepositoryLocation
  public let sharedLocation: RepositoryLocation?

  public init(location: RepositoryLocation, sharedLocation: RepositoryLocation?) {
    self.location = location
    self.sharedLocation = sharedLocation
  }
}

/// Listing, raw reads and change notification for one repository's files, on whichever host holds
/// them. The seam beside `VCSProviding`: native on this machine when no daemon serves the request,
/// workroomd otherwise.
public protocol FileProviding: Sendable {
  var context: FileContext { get }

  /// One raw listing command's result, exactly as the native runner would return it. Parsing stays
  /// in `FileListing.parse`, the only parser, so both paths agree on what a listing means.
  /// Throws `.listingTruncated` rather than returning a cut-off list.
  func list() async throws -> CommandResult

  /// The ignored listing's raw result (#901), as `list`'s is: ignored files, and each ignored
  /// folder once with a trailing `/`, never walked. `FileListing.parseIgnored` is its parser.
  func listIgnored() async throws -> CommandResult

  /// One level of the folder at `path` (repository-relative), read on the host that holds it: an
  /// ignored folder's contents, as the tree opens it. A link is never a folder.
  func listDirectory(path: String) async throws -> [FileDirectoryEntry]

  /// The file's bytes, verified on the host that holds them. `path` is repository-relative.
  /// `maxBytes` is a ceiling the READ enforces (`.tooLarge`), not a hint.
  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data

  /// A file tab's read (#896): `read` under `.followWithinRoot`, with the hash a save is guarded
  /// by, the permission bits, and whether the host will write the file. The default (in
  /// `FileWriting.swift`) hashes `read`'s bytes and says writable.
  func readContents(path: String, maxBytes: Int) async throws -> FileContents

  /// The repository-relative path `path` names once resolved on the host, through any symlink on
  /// the way (#327). `path` may hold `..`, but never one that climbs above the root as written.
  func resolve(path: String) async throws -> String

  /// What `path` (relative to the root) is on the host that holds it (#906): a file, a folder, or
  /// nothing there. A link counts as what it leads to. The default (below) probes with a one-byte
  /// read, which can't tell a folder from nothing; a daemon of file service version 4 answers
  /// `stat` itself.
  func stat(path: String) async throws -> FileStat

  /// Subscribe to changes under `root`. `nil` means this provider cannot watch — the native one —
  /// and the caller uses local FSEvents instead.
  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
}

/// What a path is on its host (`FileProviding.stat`, #906).
public enum FileStat: Equatable, Sendable {
  /// A file, its size in bytes when the host said, and the absolute path it resolves to, links
  /// followed, when the host said (a daemon from file service version 4).
  case file(size: Int?, real: String? = nil)
  /// A folder, and the absolute path it resolves to when the host said.
  case directory(real: String? = nil)
  /// Nothing there, or nothing the host will say is there.
  case missing
}

extension FileProviding {
  /// A one-byte read: a file answers with its byte or `.tooLarge`; anything else, a folder included,
  /// reads as nothing there.
  public func stat(path: String) async throws -> FileStat {
    do {
      _ = try await read(path: path, symlinks: .followWithinRoot, maxBytes: 1)
      return .file(size: nil)
    } catch FileServiceError.tooLarge {
      return .file(size: nil)
    } catch FileServiceError.notFound, FileServiceError.refused {
      return .missing
    }
  }
}
