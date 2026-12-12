import Foundation
import WorkroomGit

/// Where the diff viewer's **Edit File** puts the caret in the file tab it opens (#906): a line of
/// the file as it is now, the diff's new side.
///
/// The line is the one the user last clicked in the diff, its caret; else the first changed line
/// of the topmost hunk in view. A removed line has no new-side line of its own: it maps to the
/// line that now stands where it was removed.
@MainActor
@Observable
final class DiffEditPosition {
  /// Each diff tab's position, by tab, which the tab's own menu and title bar read: they don't hold
  /// the diff the pane loaded. A tab's goes when it closes (`forget`).
  private static var byTab: [UUID: DiffEditPosition] = [:]

  static func of(tab: UUID) -> DiffEditPosition {
    if let position = byTab[tab] { return position }
    let position = DiffEditPosition()
    byTab[tab] = position
    return position
  }

  static func forget(tab: UUID) { byTab[tab] = nil }

  /// The file whose diff is on screen: a commit's tab shows one of its files at a time.
  var descriptor: DiffDescriptor?

  /// The diff on screen, once loaded.
  var diff: UnifiedDiff? {
    didSet { if diff != oldValue { caret = nil } }
  }

  /// The line Edit File opens at in the diff on screen; nil before it loads, or with no hunks.
  var line: Int? { diff.flatMap { line(in: $0) } }

  /// The diff line last clicked, and the hunk it is in.
  private(set) var caret: (hunk: Int, line: Int)?
  /// The rows on screen of each hunk, by index: a hunk is in view while it has one.
  @ObservationIgnored private var rowsShown: [Int: Int] = [:]

  /// The hunks with a row on screen.
  var visibleHunks: Set<Int> { Set(rowsShown.keys) }

  func clicked(hunk: Int, line: Int) { caret = (hunk, line) }

  /// The diff viewer shows `descriptor`'s file, in `state`: every file it moves to is the one Edit
  /// File opens, its diff or not. One with no diff on screen (binary, too large, empty, failed or
  /// still loading) opens with no caret line.
  func shows(_ descriptor: DiffDescriptor, _ state: LoadState<UnifiedDiff>) {
    self.descriptor = descriptor
    if case .loaded(let diff) = state { self.diff = diff } else { diff = nil }
  }

  /// A click on `line` of hunk `hunk`, as the diff's rows know it: by its value, which its line
  /// numbers make unique in its hunk.
  func clicked(hunk: Int, line: UnifiedDiff.Line) {
    guard let diff, hunk < diff.hunks.count,
      let index = diff.hunks[hunk].lines.firstIndex(of: line)
    else { return }
    caret = (hunk, index)
  }

  /// A row of hunk `hunk` came on screen.
  func appeared(hunk: Int) { rowsShown[hunk, default: 0] += 1 }

  /// A row of hunk `hunk` left the screen.
  func disappeared(hunk: Int) {
    guard let shown = rowsShown[hunk] else { return }
    rowsShown[hunk] = shown > 1 ? shown - 1 : nil
  }

  /// Forgets the caret and what is on screen: another file, or the diff loaded again.
  func reset() {
    caret = nil
    rowsShown = [:]
  }

  /// The new-side line Edit File opens at in `diff`, or nil when the diff has no hunks.
  func line(in diff: UnifiedDiff) -> Int? {
    if let caret, caret.hunk < diff.hunks.count,
      caret.line < diff.hunks[caret.hunk].lines.count
    {
      return Self.newSideLine(at: caret.line, in: diff.hunks[caret.hunk])
    }
    let top = visibleHunks.min() ?? 0
    guard top < diff.hunks.count else { return nil }
    return Self.firstChangedLine(in: diff.hunks[top])
  }

  /// The new-side line of the hunk's line at `index`: its own, or for a removed line the line now
  /// where it was: the next line that has a new side, else the one after the last before it.
  nonisolated static func newSideLine(at index: Int, in hunk: UnifiedDiff.Hunk) -> Int {
    let lines = hunk.lines
    if let own = lines[index].newLine { return own }
    if let next = lines[index...].lazy.compactMap(\.newLine).first { return next }
    if let previous = lines[..<index].reversed().lazy.compactMap(\.newLine).first {
      return previous + 1
    }
    return newStart(of: hunk) ?? 1
  }

  /// The hunk's first changed line, on the new side.
  nonisolated static func firstChangedLine(in hunk: UnifiedDiff.Hunk) -> Int {
    guard let index = hunk.lines.firstIndex(where: { $0.kind != .context }) else {
      return hunk.lines.lazy.compactMap(\.newLine).first ?? newStart(of: hunk) ?? 1
    }
    return newSideLine(at: index, in: hunk)
  }

  /// `c` of the hunk's `@@ -a,b +c,d @@` header, at least 1.
  nonisolated static func newStart(of hunk: UnifiedDiff.Hunk) -> Int? {
    guard let plus = hunk.header.split(separator: " ").first(where: { $0.hasPrefix("+") }),
      let start = Int(plus.dropFirst().split(separator: ",").first ?? "")
    else { return nil }
    return max(start, 1)
  }
}
