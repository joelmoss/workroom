import Combine
import Foundation

/// In-file **Find** for `PlainFileViewer`. Unlike the terminal find (which libghostty
/// owns), the file viewer is our own SwiftUI view, so we search it ourselves: the pure case-insensitive
/// matcher here (`FileFind.matches`, unit-tested) plus a small observable model the focused viewer
/// feeds its lines into and the find bar drives. Only the focused file pane uses the (shared) model —
/// see `FileFindModel`.

/// One match: a 0-based line index and the range of the hit within that line: Character offsets
/// for a list of lines (the diff viewer's), UTF-16 offsets for a whole text (a file tab's).
struct FileFindMatch: Equatable {
  let line: Int
  let range: Range<Int>
  /// The hit's UTF-16 range in a whole text; nil for a list of lines.
  var textRange: NSRange? = nil
}

enum FileFind {
  /// Cap on total matches, so a one-character needle in a huge file can't produce an unbounded list
  /// (and the per-keystroke re-search stays cheap). Beyond this the extra hits simply aren't tracked.
  static let matchCap = 5000

  /// Every case-insensitive match of `needle` across `lines`, in document order (top to bottom,
  /// left to right). An empty needle yields no matches. Pure — unit-tested without a view.
  static func matches(in lines: [String], needle: String) -> [FileFindMatch] {
    guard !needle.isEmpty else { return [] }
    var result: [FileFindMatch] = []
    for (index, line) in lines.enumerated() {
      var searchStart = line.startIndex
      while searchStart < line.endIndex,
        let hit = line.range(
          of: needle, options: .caseInsensitive, range: searchStart..<line.endIndex)
      {
        let lo = line.distance(from: line.startIndex, to: hit.lowerBound)
        let hi = line.distance(from: line.startIndex, to: hit.upperBound)
        result.append(FileFindMatch(line: index, range: lo..<hi))
        if result.count >= matchCap { return result }
        // Advance past this hit; guard against a zero-width range (shouldn't happen for a non-empty
        // needle, but keeps the loop strictly progressing).
        searchStart =
          hit.upperBound > hit.lowerBound ? hit.upperBound : line.index(after: hit.lowerBound)
      }
    }
    return result
  }

  /// Every case-insensitive match of `needle` in a whole text, in UTF-16 offsets: a file tab's,
  /// whose text view counts in them (#895). Its cost grows with the text, so the model runs it off
  /// the main thread.
  static func matches(in text: NSString, needle: String) -> [FileFindMatch] {
    guard !needle.isEmpty, !Task.isCancelled else { return [] }
    var result: [FileFindMatch] = []
    var line = 0
    var lineStart = 0
    // How far the line count has been read: each newline is counted once, however many hits.
    // Read UTF-16 in blocks rather than messaging NSString for every unit before a distant hit.
    var units = [unichar](repeating: 0, count: min(8192, text.length))
    var counted = 0
    var searchStart = 0
    // Foundation can't cancel a range search in progress. For single-line queries
    // split at LF, never at an arbitrary UTF-16 offset: a case-insensitive hit can
    // span more units than the needle (e.g. a decomposed accent).
    let block = 128 * 1024
    var searchEnd = needle.utf8.contains(0x0A) ? text.length : 0
    while searchStart < text.length, result.count < matchCap {
      guard !Task.isCancelled else { return [] }
      if searchStart == searchEnd {
        searchEnd = text.length
        if text.length - searchStart > block {
          let newline = text.range(
            of: "\n", options: [.literal, .backwards],
            range: NSRange(location: searchStart, length: block))
          if newline.location != NSNotFound { searchEnd = newline.upperBound }
        }
      }
      let hit = text.range(
        of: needle, options: .caseInsensitive,
        range: NSRange(location: searchStart, length: searchEnd - searchStart))
      guard hit.location != NSNotFound else {
        searchStart = searchEnd
        continue
      }
      while counted < hit.location {
        guard !Task.isCancelled else { return [] }
        let length = min(units.count, hit.location - counted)
        text.getCharacters(&units, range: NSRange(location: counted, length: length))
        var offset = 0
        while offset < length {
          if units[offset] == 0x0A {
            line += 1
            lineStart = counted + offset + 1
          }
          offset += 1
        }
        counted += length
      }
      let start = hit.location - lineStart
      result.append(
        FileFindMatch(line: line, range: start..<start + hit.length, textRange: hit))
      searchStart = hit.location + max(hit.length, 1)
    }
    return result
  }
}

/// Observable state for the file find bar. The focused `PlainFileViewer` feeds its lines via
/// `setSource`; the bar binds `needle` and reads `matches`/`current`; the viewer reads the same to
/// highlight hits and scroll the current one into view. One shared instance (only the focused file
/// pane searches), owned by `AppStore`.
@MainActor
final class FileFindModel: ObservableObject {
  @Published private(set) var isOpen = false
  @Published private(set) var needle = ""
  @Published private(set) var matches: [FileFindMatch] = []
  /// Index into `matches` of the highlighted hit (0-based); 0 when there are none.
  @Published private(set) var current = 0
  /// Bumped unconditionally on every `setSource` call, even when the new `lines`/`matches`/`current`
  /// happen to equal the previous state (e.g. switching to different content whose matches are
  /// byte-identical to what was there before). `onChange(of: current)`/`onChange(of: matches)` only
  /// fire on an actual VALUE change, so a consumer that needs to react to "the underlying content
  /// changed" specifically (not "the match set changed") observes this instead.
  @Published private(set) var sourceGeneration = 0

  /// What is searched: a list of lines (the diff viewer's), searched as the needle changes, or a
  /// file tab's whole text, searched off the main thread, since a file tab shows up to 8 MB.
  private enum Source {
    case lines([String])
    case text(@MainActor () -> NSString?)

    /// Keep neither a tab's buffer nor a copy of it alive just because it had focus. Only a
    /// nonempty search takes a snapshot, and only that immutable text goes to the worker.
    static func document(_ document: FileDocument) -> Source {
      .text { [weak document] in
        guard let document else { return nil }
        if document.isDirty { return (document.text.copy() as! NSString) }
        return document.snapshot as NSString
      }
    }
  }
  private var source = Source.lines([]) {
    didSet { searchText = nil }
  }
  /// Reuse the same snapshot as the user types more of the needle.
  private var searchText: NSString?
  /// `matches` grouped by line, so `highlights(onLine:)` doesn't linear-scan the whole match list per
  /// call — needed once a caller (e.g. `DiffViewer`) calls it once per visible row on every render.
  private var matchesByLine: [Int: [Int]] = [:]
  /// A whole text's search while it runs; a newer one, or a new source, replaces it and its
  /// results are dropped. Tests await it.
  private(set) var pendingSearch: Task<Void, Never>?

  /// Point the model at the focused viewer's content and re-search with the current needle. Called
  /// when the focused file changes (or its content loads).
  func setSource(_ lines: [String]) {
    source = .lines(lines)
    sourceKey = nil
    sourceGeneration &+= 1
    recompute(resetCurrent: true)
  }

  /// Whose text `matches` are in: the key the last `setSource(text:key:)` was given, nil for a
  /// list of lines. A file tab draws the matches only when it is the one they are in: one shown
  /// before its text is handed over must not take another's offsets as its own.
  private(set) var sourceKey: AnyHashable?

  /// Point the model at a file tab's whole text (#895), `key` naming whose it is. Its matches
  /// carry their UTF-16 `textRange`s.
  func setSource(text: String, key: AnyHashable? = nil) {
    setSource(.text { text as NSString }, key: key)
  }

  func setSource(document: FileDocument, key: AnyHashable?) {
    setSource(.document(document), key: key)
  }

  private func setSource(_ newSource: Source, key: AnyHashable?) {
    source = newSource
    sourceKey = key
    // The last text's matches go now, not when the new search returns: their offsets mean
    // nothing in this text, and a view shown meanwhile would scroll to them.
    apply([], resetCurrent: true)
    sourceGeneration &+= 1
    recompute(resetCurrent: true)
  }

  /// The same file tab's text, edited (#896): searched again, keeping the current match's index,
  /// as an editor's find does while you type. `editGeneration` tells the view the new matches come
  /// from an edit, so it draws them without scrolling away from the caret.
  func updateSource(text: String, key: AnyHashable? = nil) {
    updateSource(.text { text as NSString }, key: key)
  }

  func updateSource(document: FileDocument, key: AnyHashable?) {
    updateSource(.document(document), key: key)
  }

  private func updateSource(_ newSource: Source, key: AnyHashable?) {
    guard case .text = source, sourceKey == key else { return setSource(newSource, key: key) }
    source = newSource
    // There are no matches to redraw. Marking this as an edit would suppress the scroll to
    // the first hit when the user starts typing in the field.
    guard !needle.isEmpty else { return }
    editGeneration &+= 1
    recompute(resetCurrent: false)
  }

  /// Bumped by `updateSource`: the matches that follow are the same search over edited text.
  private(set) var editGeneration = 0

  func open() { isOpen = true }

  func close() {
    isOpen = false
    needle = ""
    cancelSearch()
    searchText = nil
    matches = []
    matchesByLine = [:]
    current = 0
  }

  /// Set the search text (from the bar's field) and re-search.
  func setNeedle(_ text: String) {
    // Return in the field commits its text, the same, before going to the next match: searching
    // again would put the current match back on the first when it ends.
    guard text != needle else { return }
    needle = text
    recompute(resetCurrent: true)
  }

  func next() {
    guard !matches.isEmpty else { return }
    current = (current + 1) % matches.count
  }

  func previous() {
    guard !matches.isEmpty else { return }
    current = (current - 1 + matches.count) % matches.count
  }

  private func recompute(resetCurrent: Bool) {
    cancelSearch()
    switch source {
    case .lines(let lines):
      apply(FileFind.matches(in: lines, needle: needle), resetCurrent: resetCurrent)
    case .text(let snapshot):
      guard !needle.isEmpty, let immutable = searchText ?? snapshot() else {
        return apply([], resetCurrent: resetCurrent)
      }
      searchText = immutable
      // Both sources give us immutable strings, never the document's live NSMutableString.
      nonisolated(unsafe) let text = immutable
      let needle = needle
      pendingSearch = Task.detached(priority: .userInitiated) { [weak self] in
        let found = FileFind.matches(in: text, needle: needle)
        await self?.finishSearch(found, resetCurrent: resetCurrent)
      }
    }
  }

  private func finishSearch(_ found: [FileFindMatch], resetCurrent: Bool) {
    // Check on the main actor: the source or needle may have changed while waiting to publish.
    guard !Task.isCancelled else { return }
    apply(found, resetCurrent: resetCurrent)
    pendingSearch = nil
  }

  /// Drops a whole text's search still running: its results are for a needle or text gone.
  private func cancelSearch() {
    pendingSearch?.cancel()
    pendingSearch = nil
  }

  private func apply(_ found: [FileFindMatch], resetCurrent: Bool) {
    matches = found
    matchesByLine = Dictionary(grouping: matches.indices, by: { matches[$0].line })
    current = resetCurrent ? 0 : min(current, max(0, matches.count - 1))
  }

  var currentMatch: FileFindMatch? { matches.indices.contains(current) ? matches[current] : nil }

  var hasMatches: Bool { !matches.isEmpty }

  /// "3/12", "3/5,000+" when the search stopped at the cap, "No results", or "" while the field is
  /// empty.
  var summary: String {
    if needle.isEmpty { return "" }
    if matches.isEmpty { return "No results" }
    let more = matches.count >= FileFind.matchCap ? "+" : ""
    return "\((current + 1).formatted())/\(matches.count.formatted())\(more)"
  }

  /// The hits on a given line with whether each is the current one — for the viewer's per-line
  /// highlighting. Empty for lines with no hits (the common case), so most rows do no work.
  func highlights(onLine line: Int) -> [(range: Range<Int>, isCurrent: Bool)] {
    guard isOpen, let indices = matchesByLine[line] else { return [] }
    return indices.map { (matches[$0].range, $0 == current) }
  }
}
