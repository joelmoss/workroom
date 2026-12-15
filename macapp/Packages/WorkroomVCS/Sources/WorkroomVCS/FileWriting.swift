import CryptoKit
import Foundation

/// Saving one file of a repository, on whichever host holds it (#896, ADR 0088). The seam beside
/// `FileProviding`, as `VCSWriting` sits beside `VCSProviding`. Only the daemon's File service
/// writes: there is no native writer, local or not, so a save never takes a second route after a
/// failure that may already have written. (The one change the app makes itself is the Files tree's
/// Move to Bin on this Mac, #902: see `FileOperating`.)
public protocol FileWriting: Sendable {
  var context: FileContext { get }

  /// Replaces the file at `path` (repository-relative) with `content`, atomically: a reader sees
  /// the old bytes or the new, never part of either. The file's permission bits are kept.
  ///
  /// `expecting` is what must be on disk for the write to go ahead (`FileWriteGuard`). When it
  /// isn't, nothing is written and this throws `FileServiceError.conflict` with the hash of what is
  /// there now; sending that hash back as `.sha256` overwrites it. When the disk already holds
  /// `content`, it succeeds without writing, so a retry after a save whose answer was lost
  /// converges.
  ///
  /// `base` supplies the original bytes for a smaller transfer, only if the writer can use
  /// them. It captures an immutable snapshot and never changes the guard or the saved bytes.
  func write(
    path: String, content: Data, expecting: FileWriteGuard, base: (@Sendable () -> Data)?
  ) async throws -> FileWriteResult
}

extension FileWriting {
  public func write(path: String, content: Data, expecting: FileWriteGuard) async throws
    -> FileWriteResult
  {
    try await write(path: path, content: content, expecting: expecting, base: nil)
  }
}

/// What a save requires of the file it writes.
public enum FileWriteGuard: Equatable, Sendable {
  /// That it hashes to this: the bytes the buffer was loaded from, or last saved.
  case sha256(String)
  /// That there is none, the file deleted on disk (#897): the save creates it in its folder, which
  /// must exist. Needs File service version 3 (`FileServiceError.createUnsupported`). `mode`: the
  /// permission bits the file had when it was read, which it gets back, so a private file stays
  /// private; nil for the daemon's default, 0644.
  case absent(mode: UInt32?)

  /// Whether this is a create, whatever its mode.
  public var isAbsent: Bool {
    if case .absent = self { true } else { false }
  }
}

/// What a save wrote.
public struct FileWriteResult: Equatable, Sendable, Decodable {
  public let size: Int
  /// The hash of the bytes now on disk: the next save's `expectedSHA256`.
  public let sha256: String
  /// The permission bits now on the file.
  public let mode: UInt32

  public init(size: Int, sha256: String, mode: UInt32) {
    self.size = size
    self.sha256 = sha256
    self.mode = mode
  }
}

/// A file tab's disk check. A matching hash needs no new copy of the bytes.
public enum FileContentsCheck: Equatable, Sendable {
  case unchanged(mode: UInt32?, access: FileAccess)
  case changed(FileContents)
}

/// A file read for a file tab: its bytes, and what a save needs to know about it.
public struct FileContents: Equatable, Sendable {
  public let data: Data
  /// The hash of `data`: a save's `expectedSHA256`.
  public let sha256: String
  /// The file's permission bits, when the host said.
  public let mode: UInt32?
  /// Whether Workroom will write the file, as the host that holds it sees it.
  public let access: FileAccess

  public init(data: Data, sha256: String? = nil, mode: UInt32? = nil, access: FileAccess) {
    self.data = data
    self.sha256 = sha256 ?? FileContents.sha256(of: data)
    self.mode = mode
    self.access = access
  }

  /// The lowercase hex SHA-256 of `data`, as the daemon's File service writes it.
  public static func sha256(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  public func checked(against knownSHA256: String) -> FileContentsCheck {
    sha256 == knownSHA256 ? .unchanged(mode: mode, access: access) : .changed(self)
  }
}

/// Whether Workroom will write a file.
public enum FileAccess: Equatable, Sendable {
  case writable
  case readOnly(FileReadOnlyReason)
}

/// Why a file tab is read-only. The host decides the first four; the app the rest.
public enum FileReadOnlyReason: Equatable, Sendable {
  /// No write permission on the file.
  case filePermission
  /// No write permission on the file's folder, which the atomic save's rename needs.
  case folderPermission
  /// Inside `.git/`.
  case gitDirectory
  /// A link to a file outside the workroom, which a save never writes.
  case outsideWorkroom
  /// Its bytes aren't UTF-8 (or don't survive a round trip through the buffer).
  case notUTF8
  /// The host's daemon predates the File service's `write` (version 2).
  case hostTooOld

  /// The host's word for the first four (the File service's `unwritable` field). Any other, which
  /// a newer host may add, reads as no write permission.
  public init(unwritable: String) {
    switch unwritable {
    case "git": self = .gitDirectory
    case "folder": self = .folderPermission
    case "outside": self = .outsideWorkroom
    default: self = .filePermission
    }
  }
}

extension FileProviding {
  /// What a provider that can't say more answers: the bytes, their hash, and writable. The daemon,
  /// native and lease providers answer with what their host knows.
  public func readContents(path: String, maxBytes: Int) async throws -> FileContents {
    let data = try await read(path: path, symlinks: .followWithinRoot, maxBytes: maxBytes)
    return FileContents(data: data, access: .writable)
  }
}
