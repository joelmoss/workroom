import AppKit
import DesignSystem
import SyntaxHighlighting
import WorkroomVCS

/// Reads one working-tree file for `PlainFileViewer`: keyed by path, a stale read discarded, and
/// classified into a `LoadState`. The whole file is shown (#895); its syntax colour is
/// `FileTabHighlighter`'s, for the lines near the view.
///
/// The viewer holds it as `@State`, so it lives exactly as long as the view's identity does: a pane
/// retargeted to another file keeps the same loader (and so the generation token below), and a tab
/// reopened gets a fresh one.
@MainActor
@Observable
final class FileContentLoader {
  /// A loaded file: its whole text, and the grammar that colours it, from its path or else its
  /// first line's shebang (`#!/usr/bin/env bash`); nil leaves it plain.
  struct Text: Equatable {
    let content: String
    let grammar: GrammarID?
  }

  /// The read outcome, classified purely from the file's bytes (no I/O) so the gating is
  /// unit-testable. `.text` carries the decoded UTF-8 string.
  enum Outcome: Equatable {
    case empty
    case binary
    case tooLarge
    case text(String)
  }

  /// Files over this size aren't loaded (open them in an editor instead). Every file up to it is
  /// shown whole, and highlighted.
  nonisolated static let maxBytes = 8 * 1024 * 1024

  private(set) var state: LoadState<Text> = .loading
  /// Bumped when a file finishes loading, so the text view sets its text again only then.
  private(set) var loadToken = 0
  /// The path of whichever `.task(id:)` invocation most recently started a load at this
  /// view-identity slot — a generation token, held ALONGSIDE `Task.isCancelled` rather than
  /// instead of it. Retargeting the pane swaps the id value at a stable slot (the view instance is
  /// reused, not recreated), and cancellation delivery for that shape does not measure the same
  /// way everywhere: `AvatarView` measured `Task.isCancelled == false` throughout the outgoing
  /// invocation in the live app (2026-08-13), while `DiffViewer` measured it DELIVERED in a
  /// hosted-view harness (`DiffViewerStaleLoadTests`). The harness is not the app's view tree and
  /// the flag's delivery is an unspecified SwiftUI detail, so the flag is the guard the test proves
  /// and the token is the belt. The loader survives the slot being reused (it is the view's
  /// `@State`), so whichever invocation started LAST wins.
  @ObservationIgnored private var activePath: String?

  /// Read `path` under `directory` (or at `location`, when the file isn't on this Mac) and commit
  /// what it classifies as. Returns the text when a text file was committed, so the caller can
  /// feed find; nil for anything else, a stale read included.
  func load(path: String, directory: String, location: RepositoryLocation?) async -> String? {
    activePath = path
    state = .loading
    let outcome = await Self.loadOutcome(directory: directory, location: location, relative: path)
    // Stale-write guard (see `activePath`): a slow read of the file this pane USED to show must
    // never paint file A's text into file B's slot.
    guard !Task.isCancelled, activePath == path else { return nil }
    switch outcome {
    case .none: state = .failed("File unavailable")
    case .empty: state = .empty
    case .binary: state = .binary
    case .tooLarge: state = .tooLarge
    case .text(let content):
      let grammar = SyntaxLanguage.grammar(forPath: path, firstLine: Self.shebang(of: content))
      state = .loaded(Text(content: content, grammar: grammar))
      loadToken &+= 1
      return content
    }
    return nil
  }

  /// The most of a file's first line `shebang(of:)` reads, in UTF-8 bytes.
  nonisolated static let shebangLimit = 256

  /// A script's `#!` line, or nil when the file doesn't start with `#!`. Reads at most
  /// `shebangLimit` bytes, so an 8 MB file that is one line is not walked on the main thread.
  nonisolated static func shebang(of text: String) -> String? {
    guard text.utf8.starts(with: "#!".utf8) else { return nil }
    let start = text.utf8.prefix(shebangLimit)
    let line = start.prefix { $0 != UInt8(ascii: "\n") && $0 != UInt8(ascii: "\r") }
    return String(decoding: line, as: UTF8.self)
  }

  // MARK: Pure helpers (unit-tested)

  /// Read `relative` under `directory` through the file service and classify it, or `nil` when it
  /// cannot be shown (`.failed`).
  ///
  /// The read runs on whichever host holds the file, and CONTAINMENT is enforced there, on the opened
  /// descriptor: a committed symlink like `notes -> ~/.ssh/id_rsa` (the Files tree lists repo files)
  /// is refused rather than showing the target's contents, and a FIFO or a file swapped for a link
  /// mid-read cannot hang or escape. In-repo links are followed. This used to be a client-side
  /// path check followed by a separate open, which a remote host would have lost entirely.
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
  nonisolated static func classify(data: Data, byteCap: Int = maxBytes) -> Outcome {
    if data.isEmpty { return .empty }
    if data.count > byteCap { return .tooLarge }
    if data.prefix(8192).contains(0) { return .binary }
    guard let string = String(data: data, encoding: .utf8) else { return .binary }
    return .text(string)
  }

  /// Split into display lines, dropping the phantom empty line a trailing newline would add (so the
  /// line count matches an editor's and `FileHighlightMapper`'s).
  nonisolated static func splitLines(_ text: String) -> [String] {
    var lines = text.components(separatedBy: "\n")
    if lines.count > 1, lines.last == "" { lines.removeLast() }
    return lines
  }
}
