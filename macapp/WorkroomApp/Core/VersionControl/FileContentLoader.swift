import Foundation
import WorkroomVCS

/// Reading a working-tree file and saying what it is: the helpers file tabs (`FileDocument`), the
/// followed-files check and the script sheet share. A file tab's own text is its `FileDocument`
/// (#896).
enum FileContentLoader {
  /// The read outcome, classified purely from the file's bytes (no I/O) so the gating is
  /// unit-testable. `.text` carries the decoded UTF-8 string.
  enum Outcome: Equatable {
    case empty
    case binary
    case tooLarge
    case text(String)
  }

  /// Files over this size aren't loaded. Every file up to it is shown whole, and highlighted:
  /// the File service's `MAX_READ_BYTES`.
  static let maxBytes = 8 * 1024 * 1024

  /// The most of a file's first line `shebang(of:)` reads, in UTF-8 bytes.
  static let shebangLimit = 256

  /// A script's `#!` line, or nil when the file doesn't start with `#!`. Reads at most
  /// `shebangLimit` bytes, so an 8 MB file that is one line is not walked on the main thread.
  static func shebang(of text: String) -> String? {
    guard text.utf8.starts(with: "#!".utf8) else { return nil }
    let start = text.utf8.prefix(shebangLimit)
    let line = start.prefix { $0 != UInt8(ascii: "\n") && $0 != UInt8(ascii: "\r") }
    return String(decoding: line, as: UTF8.self)
  }

  /// Read `relative` under `directory` through the file service and classify it, or `nil` when it
  /// cannot be shown (`.failed`).
  ///
  /// The read runs on whichever host holds the file, and CONTAINMENT is enforced there, on the opened
  /// descriptor: a committed symlink like `notes -> ~/.ssh/id_rsa` (the Files tree lists repo files)
  /// is refused rather than showing the target's contents, and a FIFO or a file swapped for a link
  /// mid-read cannot hang or escape. In-repo links are followed.
  static func loadOutcome(
    directory: String, location supplied: RepositoryLocation? = nil, relative: String,
    router: RepositoryRouter = .shared
  ) async -> Outcome? {
    let resolved: RepositoryLocation? =
      if let supplied { supplied } else { try? await RepositoryLocation.local(directory) }
    guard let location = resolved else { return nil }
    do {
      let files = try await router.files(for: location)
      let data = try await files.read(
        path: relative, symlinks: .followWithinRoot, maxBytes: maxBytes)
      return classify(data: data)
    } catch FileServiceError.tooLarge {
      return .tooLarge
    } catch {
      return nil
    }
  }

  /// Classify a file's bytes into a render outcome. Empty → `.empty`; over `byteCap` → `.tooLarge`;
  /// a NUL byte in the first 8 KB or non-UTF-8 → `.binary`; else the decoded text.
  static func classify(data: Data, byteCap: Int = maxBytes) -> Outcome {
    if data.isEmpty { return .empty }
    if data.count > byteCap { return .tooLarge }
    if data.prefix(8192).contains(0) { return .binary }
    guard let string = String(data: data, encoding: .utf8) else { return .binary }
    return .text(string)
  }

  /// Split into display lines, dropping the phantom empty line a trailing newline would add (so the
  /// line count matches an editor's and `FileHighlightMapper`'s).
  static func splitLines(_ text: String) -> [String] {
    var lines = text.components(separatedBy: "\n")
    if lines.count > 1, lines.last == "" { lines.removeLast() }
    return lines
  }
}
