import Foundation

/// The Files tree's operations on one repository's files, on whichever host holds them (#902): the
/// seam beside `FileWriting`, served by the daemon's File service from version 5. Every path is
/// repository-relative, and every operation answers the path of what it made or changed.
///
/// No operation replaces anything: a name already taken is `FileServiceError.exists`. A symbolic
/// link is acted on itself, never through. Each follows the same containment rules as a save: no
/// path outside the root, and nothing inside `.git`.
///
/// `delete` here is permanent. On this Mac the Files tree never calls it: it moves the item to the
/// Bin instead (`Trashing`), so Finder's Put Back can restore it. Only a host, which has no Bin,
/// deletes for good.
public protocol FileOperating: Sendable {
  /// Whether the daemon behind it can do them: false for one from before version 5, which every
  /// operation answers with `FileServiceError.operationsUnsupported`. The tree disables its items.
  var canOperate: Bool { get }
  /// Creates an empty file at `path`, and any folders on the way to it that don't exist.
  func createFile(path: String) async throws -> String
  /// Creates a folder at `path`, and any folders on the way to it that don't exist.
  func createDirectory(path: String) async throws -> String
  /// Renames the item at `path` to `to`, whose folder must exist.
  func rename(path: String, to: String) async throws -> String
  /// Copies the item at `path` beside itself, named as Finder names a copy (`name copy.ext`, then
  /// `name copy 2.ext`); the daemon picks the name, since the app's listing can be stale.
  func duplicate(path: String) async throws -> String
  /// Deletes the item at `path` for good, a folder with everything in it.
  func delete(path: String) async throws -> String
}
