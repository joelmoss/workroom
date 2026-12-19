import Combine
import Foundation
import WorkroomSystem
import WorkroomVCS

struct FindInWorkroomRow: Identifiable, Equatable {
  enum Kind: Equatable {
    case file(matches: Int)
    case match(FileSearchMatch)
  }

  let id: Int
  let path: String
  let name: String
  let folder: String
  var kind: Kind

  init(id: Int, path: String, kind: Kind) {
    self.id = id
    self.path = path
    self.kind = kind
    if case .file = kind {
      let file = GoToFileRow(path: path, matched: [])
      name = file.name
      folder = file.folder
    } else {
      name = ""
      folder = ""
    }
  }

  var match: FileSearchMatch? {
    guard case .match(let match) = kind else { return nil }
    return match
  }
}

struct FindPreview {
  enum State { case loading, ready, unavailable }
  let path: String
  let line: Int
  let lines: [(number: Int, text: String)]
  let matchLine: Int
  let state: State
}

/// One scope's last search. Closing the box stops work, not navigation through the results.
@MainActor
final class FindInWorkroomModel: ObservableObject {
  enum Phase: Equatable {
    case resolving, notARepository, idle, searching, finished
    case failed(String, retryable: Bool)
  }

  @Published var query = "" {
    didSet { if query != oldValue { queryChanged(from: oldValue) } }
  }
  @Published var globsText = "" {
    didSet { if globsText != oldValue { schedule(after: debounce) } }
  }
  @Published var caseSensitive = false { didSet { schedule(after: .zero) } }
  @Published var wholeWord = false { didSet { schedule(after: .zero) } }
  @Published var regex = false { didSet { schedule(after: .zero) } }
  @Published var includeIgnored = false { didSet { schedule(after: .zero) } }
  @Published private(set) var phase: Phase = .resolving
  @Published private(set) var visibleRows: [FindInWorkroomRow] = []
  @Published private(set) var matchCount = 0 {
    didSet { if (oldValue == 0) != (matchCount == 0) { onResultsChanged?(matchCount > 0) } }
  }
  @Published private(set) var fileCount = 0
  @Published private(set) var end: FileSearchEnd?
  @Published private(set) var collapsed: Set<String> = []
  @Published var selectedID: Int? {
    didSet { if selectedID != oldValue { updatePreview() } }
  }
  @Published private(set) var preview: FindPreview?
  var onResultsChanged: ((Bool) -> Void)?
  private(set) var fileRoot: String?
  private var scope: GoToFileScope
  private let listings: FileListingStore
  private let resolveContaining: @Sendable (String) async -> GitRepositoryProbe.Discovery
  private let searcher: @Sendable (RepositoryLocation) async throws -> FileSearching
  private let reader: @Sendable (RepositoryLocation, String) async -> FileContentLoader.Outcome?
  private let debounce: Duration
  private var location: RepositoryLocation?
  private var resolving: Task<Void, Never>?
  private var pending: Task<Void, Never>?
  private var consumer: Task<Void, Never>?
  private var handle: FileSearchHandle?
  private var generation = 0
  private var firstBatch = true
  private var lastQuery: FileSearchQuery?
  private var allRows: [FindInWorkroomRow] = []
  private var position: [Int: Int] = [:]
  private var lastHeader = 0
  private var restoreSelection: (path: String, line: Int)?
  private var previewTask: Task<Void, Never>?
  private var cache: [(path: String, lines: [String])] = []

  init(
    scope: GoToFileScope,
    searcher: @escaping @Sendable (RepositoryLocation) async throws -> FileSearching = {
      try await RepositoryRouter.shared.fileSearcher(for: $0)
    },
    reader: @escaping @Sendable (RepositoryLocation, String) async -> FileContentLoader.Outcome? = {
      await FileContentLoader.loadOutcome(directory: $0.path, location: $0, relative: $1)
    },
    listings: FileListingStore = .shared,
    resolveContaining: @escaping @Sendable (String) async -> GitRepositoryProbe.Discovery = {
      await ShellEnvironment.settled()
      return await GitRepositoryProbe().discoverRepository(containing: $0)
    }, debounce: Duration = .milliseconds(150)
  ) {
    self.scope = scope
    self.searcher = searcher
    self.reader = reader
    self.listings = listings
    self.resolveContaining = resolveContaining
    self.debounce = debounce
    fileRoot = scope.root
  }

  var rootName: String { ((location?.path ?? scope.target.path) as NSString).lastPathComponent }
  var selectedRow: FindInWorkroomRow? {
    selectedID.flatMap { position[$0] }.map { visibleRows[$0] }
  }
  var summary: String {
    let results = matchCount == 1 ? "1 result" : "\(matchCount.formatted()) results"
    let files = fileCount == 1 ? "1 file" : "\(fileCount.formatted()) files"
    let count = matchCount == 0 ? "No results" : "\(results) in \(files)"
    switch end {
    case .truncated: return "First \(count). Narrow the search to see the rest."
    case .timedOut: return "\(count). The search stopped after a minute."
    default: return count
    }
  }

  private var request: FileSearchQuery {
    FileSearchQuery(
      text: query, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: regex,
      includeIgnored: includeIgnored,
      globs: globsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty })
  }

  func seed(_ text: String) {
    guard regex else {
      query = text
      return
    }
    var escaped = ""
    for character in text {
      if #"\^$.|?*+()[]{}"#.contains(character) { escaped.append("\\") }
      escaped.append(character)
    }
    query = escaped
  }

  /// A field shown while git resolves the terminal's directory can already hold typed text.
  /// Keep the field, but bind its future searches to the repository we actually found.
  func bindRepository(_ resolved: GoToFileScope) {
    guard case .containing = scope.repository else { return }
    scope = resolved
    fileRoot = resolved.root
  }

  func start() {
    stop()
    if visibleRows.isEmpty { phase = .resolving }
    resolving = Task { [weak self, scope, listings, resolveContaining] in
      let found = await scope.resolveRepository(
        listings: listings, resolveContaining: resolveContaining)
      guard let self, !Task.isCancelled else { return }
      guard let found else {
        clear()
        phase = .notARepository
        return
      }
      location = found.location
      fileRoot = found.root
      updatePreview()
      schedule(after: .zero)
    }
  }

  func stop() {
    resolving?.cancel()
    location = nil
    cancelRun()
    previewTask?.cancel()
    cache.removeAll()
  }

  private func cancelRun() {
    generation += 1
    pending?.cancel()
    consumer?.cancel()
    if let handle {
      self.handle = nil
      Task.detached { await handle.cancel() }
    }
  }

  func retry() { schedule(after: .zero) }

  private func schedule(after delay: Duration) {
    guard let location else { return }
    cancelRun()
    guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
      clear()
      phase = .idle
      return
    }
    pending = Task { [weak self, generation] in
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled else { return }
      await self?.run(at: location, generation: generation)
    }
  }

  private func run(at location: RepositoryLocation, generation current: Int) async {
    let query = request
    restoreSelection = nil
    if lastQuery == query, let row = selectedRow, let match = row.match {
      restoreSelection = (row.path, match.line)
    }
    lastQuery = query
    phase = .searching
    firstBatch = true
    end = nil
    let (stream, continuation) = AsyncStream<FileSearchEvent>.makeStream()
    consumer = Task { [weak self] in
      for await event in stream {
        guard let self, self.generation == current else { break }
        self.apply(event)
      }
    }
    do {
      let service = try await searcher(location)
      try Task.checkCancellation()
      let started = try await service.search(query) { event in
        continuation.yield(event)
        switch event {
        case .ended, .lost: continuation.finish()
        case .results: break
        }
      }
      guard generation == current else {
        await started.cancel()
        return
      }
      if phase == .searching { handle = started }
    } catch {
      continuation.finish()
      guard generation == current, !(error is CancellationError) else { return }
      consumer?.cancel()
      clear()
      switch error {
      case FileServiceError.invalidPattern(let message): phase = .failed(message, retryable: false)
      case FileServiceError.searchUnsupported:
        phase = .failed(error.localizedDescription, retryable: false)
      default: phase = .failed(error.localizedDescription, retryable: true)
      }
    }
  }

  private func apply(_ event: FileSearchEvent) {
    switch event {
    case .results(let files):
      if firstBatch {
        // A new grep may already see edits made while the last preview was on screen.
        cache.removeAll(keepingCapacity: true)
        allRows.removeAll(keepingCapacity: true)
        selectedID = nil
        firstBatch = false
        fileCount = 0
      }
      var added: [FindInWorkroomRow] = []
      var headers = fileCount
      for file in files where !file.matches.isEmpty {
        if (added.last ?? allRows.last)?.path == file.path {
          if lastHeader < allRows.count {
            allRows[lastHeader].kind = .file(
              matches: allRows.count - lastHeader - 1 + file.matches.count)
          } else {
            added[lastHeader - allRows.count].kind = .file(
              matches: allRows.count + added.count - lastHeader - 1 + file.matches.count)
          }
        } else {
          lastHeader = allRows.count + added.count
          headers += 1
          added.append(
            .init(id: lastHeader, path: file.path, kind: .file(matches: file.matches.count)))
        }
        for match in file.matches {
          added.append(.init(id: allRows.count + added.count, path: file.path, kind: .match(match)))
        }
      }
      allRows.append(contentsOf: added)
      fileCount = headers
      matchCount = allRows.count - headers
      rebuild()
      if let restoreSelection,
        let row = added.first(where: {
          $0.path == restoreSelection.path && $0.match?.line == restoreSelection.line
        }),
        position[row.id] != nil
      {
        selectedID = row.id
        self.restoreSelection = nil
      }
    case .ended(let outcome):
      handle = nil
      if firstBatch { clear() }
      end = outcome
      if case .failed(let message) = outcome {
        phase = .failed(message, retryable: true)
      } else {
        phase = .finished
      }
    case .lost:
      handle = nil
      clear()
      phase = .failed("Lost the connection to the host.", retryable: true)
    }
  }

  private func clear() {
    allRows.removeAll()
    visibleRows = []
    position.removeAll()
    matchCount = 0
    fileCount = 0
    end = nil
    selectedID = nil
  }

  private func rebuild() {
    var rows: [FindInWorkroomRow] = []
    rows.reserveCapacity(allRows.count)
    position.removeAll(keepingCapacity: true)
    for row in allRows where row.match == nil || !collapsed.contains(row.path) {
      position[row.id] = rows.count
      rows.append(row)
    }
    visibleRows = rows
    if let selectedID, position[selectedID] != nil { return }
    selectedID = rows.first { $0.match != nil }?.id
  }

  func toggleCollapsed(_ path: String) {
    let previous = selectedID
    if !collapsed.insert(path).inserted { collapsed.remove(path) }
    rebuild()
    if let previous, position[previous] == nil {
      selectedID =
        visibleRows.lazy.filter { $0.match != nil }.min {
          abs($0.id - previous) < abs($1.id - previous)
        }?.id
    }
  }

  func move(_ step: Int) { advance(step, wrapping: false) }

  private func advance(_ step: Int, wrapping: Bool) {
    guard step != 0, !visibleRows.isEmpty else { return }
    restoreSelection = nil
    var index = selectedID.flatMap { position[$0] } ?? (step > 0 ? -1 : visibleRows.count)
    for _ in visibleRows.indices {
      index += step.signum()
      if !visibleRows.indices.contains(index) {
        guard wrapping else { return }
        index = step > 0 ? 0 : visibleRows.count - 1
      }
      if visibleRows[index].match != nil {
        selectedID = visibleRows[index].id
        return
      }
    }
  }

  func step(_ forward: Bool) -> (path: String, reveal: FileReveal)? {
    advance(forward ? 1 : -1, wrapping: true)
    return selectedID.flatMap { open(rowID: $0) }
  }

  func open(rowID: Int) -> (path: String, reveal: FileReveal)? {
    guard let index = position[rowID] else { return nil }
    var row = visibleRows[index]
    if row.match == nil {
      guard let first = allRows.first(where: { $0.path == row.path && $0.match != nil }) else {
        return nil
      }
      row = first
    }
    guard let match = row.match else { return nil }
    if position[row.id] != nil { selectedID = row.id }
    return (
      row.path,
      FileReveal(
        line: match.line, column: match.column, length: match.length, lineFeedsOnly: true)
    )
  }
}

extension FindInWorkroomModel {
  /// Only refine complete literal results. A clipped line may match outside the preview, so let
  /// git decide it. Preserve row identities until the replacement batch arrives.
  private func queryChanged(from old: String) {
    defer { schedule(after: debounce) }
    guard end == .done, !regex, !wholeWord, !old.isEmpty, query.contains(old),
      var previous = lastQuery
    else { return }
    guard previous.text == old else { return }
    previous.text = query
    guard previous == request else { return }
    lastQuery = previous
    var rows: [FindInWorkroomRow] = []
    var header: FindInWorkroomRow?
    var headerIndex = 0
    var headers = 0
    for var row in allRows {
      guard var match = row.match else {
        header = row
        continue
      }
      if !match.cutStart && !match.cutEnd {
        let text = match.text as NSString
        let options: NSString.CompareOptions =
          caseSensitive ? [.literal] : [.literal, .caseInsensitive]
        var ranges: [Range<Int>] = []
        var start = 0
        while start < text.length && ranges.count < 64 {
          let hit = text.range(
            of: query, options: options,
            range: NSRange(location: start, length: text.length - start))
          guard hit.location != NSNotFound, hit.length > 0 else { break }
          start = NSMaxRange(hit)
          ranges.append(hit.location..<start)
        }
        guard let first = ranges.first else { continue }
        if let column = match.column, let original = match.ranges.first {
          match.column = column + first.lowerBound - original.lowerBound
        }
        match.length = first.count
        match.ranges = ranges
        row.kind = .match(match)
      }
      if let file = header {
        headerIndex = rows.count
        rows.append(file)
        headers += 1
        header = nil
      }
      rows.append(row)
      rows[headerIndex].kind = .file(matches: rows.count - headerIndex - 1)
    }
    allRows = rows
    fileCount = headers
    matchCount = rows.count - headers
    rebuild()
  }

  private func updatePreview() {
    previewTask?.cancel()
    guard let location, let row = selectedRow, let match = row.match else {
      preview = nil
      return
    }
    let path = row.path
    let line = match.line
    if let index = cache.firstIndex(where: { $0.path == path }) {
      let hit = cache.remove(at: index)
      cache.append(hit)
      showPreview(path, line, hit.lines)
      return
    }
    preview = FindPreview(path: path, line: line, lines: [], matchLine: line, state: .loading)
    previewTask = Task { [weak self, reader] in
      try? await Task.sleep(for: .milliseconds(60))
      guard !Task.isCancelled else { return }
      let outcome = await reader(location, path)
      guard !Task.isCancelled else { return }
      guard case .text(let text) = outcome else {
        self?.preview = FindPreview(
          path: path, line: line, lines: [], matchLine: line, state: .unavailable)
        return
      }
      let lines = await Task.detached { FileContentLoader.splitLines(text) }.value
      guard let self, !Task.isCancelled else { return }
      if text.utf8.count <= 1_048_576 {
        if cache.count == 4 { cache.removeFirst() }
        cache.append((path, lines))
      }
      showPreview(path, line, lines)
    }
  }

  private func showPreview(_ path: String, _ line: Int, _ lines: [String]) {
    guard lines.indices.contains(line - 1) else {
      preview = FindPreview(path: path, line: line, lines: [], matchLine: line, state: .unavailable)
      return
    }
    let context = (max(1, line - 4)...min(lines.count, line + 4)).map { ($0, lines[$0 - 1]) }
    preview = FindPreview(path: path, line: line, lines: context, matchLine: line, state: .ready)
  }
}
