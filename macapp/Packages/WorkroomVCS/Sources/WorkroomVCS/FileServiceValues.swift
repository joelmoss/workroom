import Foundation

/// How a host-side read treats symbolic links. The raw values are the wire's `symlinks` field.
public enum FileSymlinkPolicy: String, Sendable {
  /// The file viewer: follow links, but only to a target inside the root.
  case followWithinRoot = "follow_within_root"
  /// A file tab (#896): follow links wherever they lead; a target outside the root reads as
  /// read-only. File service version 2.
  case follow
  /// Diff highlighting: a leaf link's diff is its target's PATH TEXT, so it is refused outright.
  case refuse
}

/// One entry of a folder read on its host (`FileProviding.listDirectory`).
public struct FileDirectoryEntry: Equatable, Sendable, Decodable {
  public let name: String
  /// Opens as a folder: a folder, or a link to a folder inside the root.
  public let directory: Bool
  /// Set when the entry is a symbolic link: where it leads. An older host never sets it, and its
  /// links are files.
  public let link: FileLink?

  public init(name: String, directory: Bool, link: FileLink? = nil) {
    self.name = name
    self.directory = directory
    self.link = link
  }
}

/// Where a symbolic link in a folder leads (#901).
public struct FileLink: Equatable, Sendable, Decodable {
  public enum Kind: String, Equatable, Sendable, Decodable {
    /// To something inside the root, other than the root itself: it opens as what it leads to.
    case inside
    /// Out of the root, or to the root itself: it doesn't open.
    case outside
    /// To nothing, or round a loop of links: it doesn't open.
    case broken

    /// A kind a newer host adds is one that doesn't open.
    public init(from decoder: Decoder) throws {
      self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .outside
    }
  }

  public let kind: Kind
  /// For `inside`, the root-relative path it leads to; otherwise the link's own text.
  public let target: String

  public init(kind: Kind, target: String) {
    self.kind = kind
    self.target = target
  }
}

/// Why a file-service call failed, typed so a caller can tell "too large" from "refused" from "gone".
public enum FileServiceError: Error, Equatable, Sendable, LocalizedError {
  /// Containment refused it: a path escaping the root, a link under `.refuse`, or not a regular file.
  case refused(String)
  case tooLarge
  case notFound(String)
  /// The listing exceeded the 4 MiB capture cap. Never surfaced as a shortened list.
  case listingTruncated
  /// A save found the file on disk changed since it was loaded (#896): nothing was written.
  /// `diskSHA256` is the hash of what is there now, which an overwrite sends back.
  case conflict(diskSHA256: String)
  /// The host's daemon predates the File service's `write` (version 2).
  case writeUnsupported
  /// The host's daemon predates creating a file that was deleted on disk (version 3, #897).
  case createUnsupported
  /// A create, rename or duplicate would take a name that is already taken (#902): the
  /// repository-relative path that is.
  case exists(String)
  /// The host's daemon predates the Files tree's operations (version 5, #902).
  case operationsUnsupported
  /// The daemon couldn't admit the request. A config file hasn't been checked yet.
  case busy(String)
  /// No read/write slot was available. The daemon did not start the write.
  case writeSlotBusy(String)
  /// The host's daemon predates Find in Workroom's `search` (version 9, #904).
  case searchUnsupported
  /// A search's regular expression or file glob is invalid: the message to show.
  case invalidPattern(String)
  case failed(String)

  public var errorDescription: String? {
    switch self {
    case .refused(let detail): return "File access refused: \(detail)"
    case .tooLarge: return "File too large."
    case .notFound(let detail): return "File not found: \(detail)"
    case .listingTruncated: return "Too many files to list."
    case .conflict: return "The file changed on disk since it was opened."
    case .writeUnsupported: return "The host's Workroom is too old to save files."
    case .createUnsupported:
      return "The host's Workroom is too old to create a file that was deleted."
    case .exists(let path):
      return "“\((path as NSString).lastPathComponent)” already exists."
    case .operationsUnsupported:
      return "The host's Workroom is too old to change files. Update Workroom on the host."
    case .searchUnsupported:
      return "The host's Workroom is too old to search its files. Update Workroom on the host."
    case .busy(let detail), .writeSlotBusy(let detail), .invalidPattern(let detail),
      .failed(let detail):
      return detail
    }
  }
}

/// What a watch subscription reports. `.lost` is synthesized locally when the connection carrying the
/// subscription dies; the daemon sends the other two.
public enum FileWatchEvent: Equatable, Sendable {
  /// `overflow` means some changes are not listed (a cap was hit, or the OS lost track): treat the
  /// batch as relevant to every filter.
  case changed(paths: [String], overflow: Bool)
  /// The watched root went away or the watcher failed; the subscription is over.
  case ended(reason: String)
  /// The connection ended. The subscription is gone and the state behind it may be stale.
  case lost
}

public struct FileWatchHandle: Sendable {
  /// Stops the subscription. Idempotent, and safe after the connection is gone.
  public let cancel: @Sendable () async -> Void

  public init(cancel: @escaping @Sendable () async -> Void) {
    self.cancel = cancel
  }
}
