import AppKit
import Carbon.HIToolbox
import Foundation
import Synchronization
import WorkroomVCS
import XCTest

@testable import Workroom

private final class SearchSource: FileSearching {
  struct Call: Sendable {
    let query: FileSearchQuery
    let send: @Sendable (FileSearchEvent) -> Void
  }

  let context: FileContext
  let calls = Mutex<[Call]>([])
  let cancelled = Mutex<[Int]>([])
  let reads = Mutex<[String]>([])
  var queries: [FileSearchQuery] { calls.withLock { $0.map(\.query) } }

  init(_ location: RepositoryLocation) {
    context = FileContext(location: location, sharedLocation: nil)
  }

  func search(_ query: FileSearchQuery, onEvent: @escaping @Sendable (FileSearchEvent) -> Void)
    async throws -> FileSearchHandle
  {
    if query.regex && query.text == "(" { throw FileServiceError.invalidPattern("Bad expression") }
    let index = calls.withLock { calls in
      calls.append(Call(query: query, send: onEvent))
      return calls.count - 1
    }
    return FileSearchHandle { [weak self] in self?.cancelled.withLock { $0.append(index) } }
  }

  func send(_ event: FileSearchEvent, to index: Int = 0) {
    let callback = calls.withLock { $0[index].send }
    callback(event)
  }

  func read(_ path: String) -> FileContentLoader.Outcome {
    reads.withLock { $0.append(path) }
    if path == "binary" { return .binary }
    return .text((1...15).map { "line \($0)" }.joined(separator: "\n"))
  }
}

@MainActor
final class FindInWorkroomTests: XCTestCase {
  private func waitUntil(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line)
    async throws
  {
    let deadline = ContinuousClock.now + .seconds(3)
    while !ready() {
      if ContinuousClock.now >= deadline {
        XCTFail("Condition not reached", file: file, line: line)
        throw CancellationError()
      }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private func started(_ query: String = "foo", debounce: Duration = .zero) async throws
    -> (FindInWorkroomModel, SearchSource)
  {
    let location = try await RepositoryLocation.local(NSTemporaryDirectory())
    let target = TerminalTarget(
      id: .workroom(project: location.path, name: "find"), title: "find", path: location.path,
      unavailability: nil)
    let source = SearchSource(location)
    let model = FindInWorkroomModel(
      scope: GoToFileScope(repository: .location(location), target: target),
      searcher: { _ in source }, reader: { _, path in source.read(path) }, debounce: debounce)
    model.query = query
    model.start()
    if query.isEmpty {
      try await waitUntil { model.phase == .idle }
    } else {
      try await waitUntil { source.queries.count == 1 }
    }
    return (model, source)
  }

  private func file(_ path: String, _ lines: Int...) -> FileSearchFile {
    FileSearchFile(
      path: path,
      matches: lines.map {
        FileSearchMatch(line: $0, column: 3, length: 3, text: "foo", ranges: [0..<3])
      })
  }

  // Value: protects=one file header across batches and its first reveal; fails_when=an event
  // boundary duplicates the file, loses a match or opens at column one; seam=streaming source
  func testContinuationUpdatesOneHeaderAndOpensItsFirstMatch() async throws {
    let (model, source) = try await started()
    defer { model.stop() }
    source.send(.results([file("a", 4, 5)]))
    source.send(.results([file("a", 6), file("b", 7)]))
    source.send(.ended(.done))
    try await waitUntil { model.phase == .finished }
    XCTAssertEqual(model.summary, "4 results in 2 files")
    let first = try XCTUnwrap(model.visibleRows.first)
    XCTAssertEqual(first.kind, .file(matches: 3))
    let result = try XCTUnwrap(model.open(rowID: first.id))
    XCTAssertEqual(result.path, "a")
    XCTAssertEqual(result.reveal.line, 4)
    XCTAssertEqual(result.reveal.column, 3)
    XCTAssertEqual(result.reveal.length, 3)
  }

  // Value: protects=old results stay visible without late events replacing the new ones;
  // fails_when=cancellation clears the list or stale events cross generations; seam=streaming source
  func testReplacementAndLateEvents() async throws {
    let (model, source) = try await started()
    defer { model.stop() }
    source.send(.results([file("old", 1)]))
    try await waitUntil { model.matchCount == 1 }
    model.query = "new"
    try await waitUntil { source.queries.count == 2 && source.cancelled.withLock { $0 == [0] } }
    XCTAssertEqual(model.selectedRow?.path, "old")
    source.send(.results([file("new", 2)]), to: 1)
    source.send(.results([file("late", 3)]))
    source.send(.ended(.failed("late")))
    source.send(.ended(.done), to: 1)
    try await waitUntil { model.phase == .finished }
    XCTAssertEqual(model.selectedRow?.path, "new")
    XCTAssertEqual(model.summary, "1 result in 1 file")
    model.query = "  "
    XCTAssertEqual(model.phase, .idle)
    XCTAssertNil(model.selectedID)
    XCTAssertTrue(model.visibleRows.isEmpty)
  }

  // Value: protects=typing coalesces but an option takes effect immediately, including a cleared
  // Files field; fails_when=debounce starts every query or delays toggles; seam=recorded requests
  func testTypingAndOptions() async throws {
    let (model, source) = try await started("", debounce: .milliseconds(150))
    defer { model.stop() }
    model.query = "a"
    model.query = "ab"
    model.query = "abc"
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertTrue(source.queries.isEmpty)
    try await waitUntil { !source.queries.isEmpty }
    XCTAssertEqual(source.queries.map(\.text), ["abc"])
    model.globsText = "  lib/, , !vendor "
    model.caseSensitive = true
    let limit = ContinuousClock.now + .milliseconds(130)
    try await waitUntil { source.queries.count == 2 }
    XCTAssertLessThan(ContinuousClock.now, limit)
    XCTAssertEqual(
      source.queries.last,
      FileSearchQuery(text: "abc", caseSensitive: true, globs: ["lib/", "!vendor"]))
    model.globsText = ""
    try await waitUntil { source.queries.count == 3 }
    XCTAssertEqual(source.queries.last?.globs, [])
  }

  // Value: protects=the result limit is visible and an invalid expression isn't retried;
  // fails_when=partial results look complete or the error offers a pointless retry; seam=fake search
  func testTruncationErrorAndSeed() async throws {
    let (model, source) = try await started()
    defer { model.stop() }
    source.send(
      .results([FileSearchFile(path: "a", matches: (1...5000).map { .init(line: $0, text: "foo") })]
      ))
    source.send(.ended(.truncated))
    try await waitUntil { model.phase == .finished }
    XCTAssertEqual(
      model.summary,
      "First \(5000.formatted()) results in 1 file. Narrow the search to see the rest.")
    model.regex = true
    model.query = "("
    try await waitUntil { model.phase == .failed("Bad expression", retryable: false) }
    XCTAssertTrue(model.visibleRows.isEmpty)
    model.seed("a.b")
    XCTAssertEqual(model.query, #"a\.b"#)
  }

  // Value: protects=arrow navigation clamps, result shortcuts wrap and collapsing hides matches;
  // fails_when=a header takes selection or navigation opens a hidden result; seam=grouped rows
  func testNavigationAndCollapse() async throws {
    let (model, source) = try await started()
    defer { model.stop() }
    source.send(.results([file("a", 2, 5), file("b", 7)]))
    try await waitUntil { model.matchCount == 3 }
    model.move(-1)
    XCTAssertEqual(model.selectedRow?.match?.line, 2)
    model.move(1)
    model.move(1)
    model.move(1)
    XCTAssertEqual(model.selectedRow?.match?.line, 7)
    XCTAssertEqual(model.step(true)?.reveal.line, 2)
    XCTAssertEqual(model.step(false)?.reveal.line, 7)
    model.toggleCollapsed("b")
    XCTAssertEqual(model.selectedRow?.match?.line, 5)
    XCTAssertEqual(model.visibleRows.compactMap(\.match).map(\.line), [2, 5])
    model.toggleCollapsed("a")
    XCTAssertNil(model.selectedID)
    model.toggleCollapsed("b")
    XCTAssertEqual(model.selectedRow?.match?.line, 7)
  }

  // Value: protects=immediate narrowing before the next batch; fails_when=uncertain cut lines
  // vanish, empty headers remain, or highlights refer to the old query; seam=completed literal run
  func testNarrowingAndCutRows() async throws {
    let (model, source) = try await started(debounce: .seconds(1))
    defer { model.stop() }
    source.send(
      .results([
        FileSearchFile(
          path: "a",
          matches: [
            .init(line: 1, text: "Foo bar", ranges: [0..<3]),
            .init(line: 2, text: "foo baz", ranges: [0..<3]),
          ]),
        file("b", 3),
        FileSearchFile(path: "c", matches: [.init(line: 4, text: "foo", cutEnd: true)]),
      ]))
    source.send(.ended(.done))
    try await waitUntil { model.phase == .finished }
    model.query = "foo ba"
    XCTAssertEqual(model.visibleRows.compactMap(\.match).map(\.line), [1, 2, 4])
    model.query = "foo bar"
    let matches = model.visibleRows.compactMap(\.match)
    XCTAssertEqual(matches.map(\.line), [1, 4])
    XCTAssertEqual(matches.first?.ranges, [0..<7])
    XCTAssertEqual(model.visibleRows.first?.kind, .file(matches: 1))
    XCTAssertEqual(model.fileCount, 2)
    XCTAssertEqual(source.queries.count, 1)
  }

  // Value: protects=nearby lines, a synchronous cache hit and a binary fallback; fails_when=a
  // second selection rereads the file or the last file's preview stays up; seam=recorded file reads
  func testPreviewAndCache() async throws {
    let (model, source) = try await started()
    defer { model.stop() }
    source.send(.results([file("a", 6, 7), file("binary", 1)]))
    try await waitUntil { model.preview?.state == .ready }
    XCTAssertEqual(model.preview?.lines.map(\.number), Array(2...10))
    model.move(1)
    XCTAssertEqual(model.preview?.lines.map(\.number), Array(3...11))
    XCTAssertEqual(source.reads.withLock { $0 }, ["a"])
    model.move(1)
    try await waitUntil { model.preview?.state == .unavailable }
    XCTAssertEqual(model.preview?.path, "binary")
    XCTAssertEqual(source.reads.withLock { $0 }, ["a", "binary"])
    model.query = "another"
    try await waitUntil { source.queries.count == 2 }
    source.send(.results([file("a", 8)]), to: 1)
    try await waitUntil { model.preview?.state == .ready }
    XCTAssertEqual(source.reads.withLock { $0 }, ["a", "binary", "a"])
  }

  /// A presenter whose terminal folders sit in `/r`, except `/r/nested`, a repository of its own,
  /// and whose searches all go to `source`.
  private func makePresenter() async throws -> (FindInWorkroomPresenter, SearchSource) {
    let location = try await RepositoryLocation.local(NSTemporaryDirectory())
    let source = SearchSource(location)
    let presenter = FindInWorkroomPresenter(
      resolveContaining: { folder in
        let root = folder.hasPrefix("/r/nested") ? "/r/nested" : "/r"
        return .repository(FollowedFolder.Repository(root: root, branch: nil, isWritable: true))
      },
      makeModel: { scope in
        FindInWorkroomModel(
          scope: GoToFileScope(repository: .location(location), target: scope.target),
          searcher: { _ in source }, reader: { _, path in source.read(path) }, debounce: .zero)
      })
    return (presenter, source)
  }

  private func terminal(_ title: String) -> TerminalTarget {
    TerminalTarget(
      id: .standalone(UUID(uuidString: "00000000-0000-0000-0000-000000000904")!), title: title,
      path: "/r", unavailability: nil)
  }

  // Value: protects=one kept search per target and repository; fails_when=a cd within the
  // repository, the inspector resolving the folder or a title change loses the search, or a
  // nested repository steps through its parent's results; seam=presenter cache and step
  func testSearchIsKeptPerTargetAndRepository() async throws {
    let (presenter, source) = try await makePresenter()
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled],
      backing: .buffered, defer: true)
    let atRoot = GoToFileScope(repository: .containing("/r"), target: terminal("zsh"))
    presenter.toggle(in: window, scope: atRoot, seed: { _ in "seed" }, open: { _, _, _ in })
    let draft = try XCTUnwrap(presenter.model)
    draft.query = "typing"
    try await waitUntil { source.queries.count == 1 }
    XCTAssertTrue(presenter.model === draft)
    XCTAssertEqual(draft.query, "typing")
    presenter.close()
    presenter.toggle(in: window, scope: atRoot, seed: { _ in "foo" }, open: { _, _, _ in })
    try await waitUntil { presenter.isShown(in: window) && source.queries.count == 2 }
    let model = try XCTUnwrap(presenter.model)
    source.send(.results([file("a", 4)]), to: 1)
    source.send(.ended(.done), to: 1)
    try await waitUntil { model.phase == .finished }
    presenter.close()

    let resolved = GoToFileScope(repository: .folder("/r"), target: terminal("vim"), root: "/r")
    XCTAssertTrue(presenter.cachedModel(for: resolved) === model)
    XCTAssertTrue(presenter.hasResults(for: resolved))
    let inSource = GoToFileScope(repository: .containing("/r/src"), target: terminal("make"))
    let sourceScope = await presenter.resolved(inSource)
    XCTAssertTrue(presenter.cachedModel(for: sourceScope) === model)
    let nested = GoToFileScope(repository: .containing("/r/nested/x"), target: terminal("zsh"))
    let nestedScope = await presenter.resolved(nested)
    XCTAssertNil(presenter.cachedModel(for: nestedScope))

    var opened: [String] = []
    XCTAssertTrue(
      presenter.step(
        forward: true, scope: inSource,
        open: { path, _, _ in
          opened.append(path)
        }))
    XCTAssertTrue(
      presenter.step(
        forward: true, scope: inSource,
        open: { path, _, _ in
          opened.append(path)
        }))
    try await waitUntil { opened == ["a", "a"] }

    presenter.toggle(in: window, scope: inSource, seed: { _ in nil }, open: { _, _, _ in })
    try await waitUntil { presenter.model === model }
    XCTAssertEqual(model.query, "foo")
    model.globsText = "*.swift"
    model.caseSensitive = true
    presenter.close()

    presenter.toggle(in: window, scope: inSource, seed: { _ in nil }, open: { _, _, _ in })
    let typing = try XCTUnwrap(presenter.model)
    typing.query = "fresh"
    try await waitUntil { presenter.cachedModel(for: resolved) === typing }
    XCTAssertEqual(typing.query, "fresh")
    XCTAssertEqual(typing.globsText, "*.swift")
    XCTAssertTrue(typing.caseSensitive)
    presenter.close()
  }

  // Value: protects=a saved query survives reopening over the match it revealed, and only that
  // match; fails_when=another file's or another text's selection at the same place is taken for
  // the reveal and dropped; seam=selection comparison
  func testOnlyTheRevealedMatchKeepsTheQuery() async throws {
    let (model, source) = try await started()
    defer { model.stop() }
    source.send(
      .results([
        FileSearchFile(
          path: "a.txt",
          matches: [FileSearchMatch(line: 1, column: 1, length: 3, text: "foo", ranges: [0..<3])])
      ]))
    try await waitUntil { model.selectedRow?.match != nil }
    let root = "/w"
    let revealed = FindSelection(file: "/w/a.txt", text: "foo", line: 1, column: 1)
    XCTAssertTrue(FindInWorkroom.isReveal(revealed, of: model, targetPath: root))
    for other in [
      FindSelection(file: "/w/b.txt", text: "foo", line: 1, column: 1),
      FindSelection(file: "/w/a.txt", text: "bar", line: 1, column: 1),
      FindSelection(file: "/w/a.txt", text: "foo", line: 2, column: 1),
    ] {
      XCTAssertFalse(FindInWorkroom.isReveal(other, of: model, targetPath: root), "\(other)")
    }
  }

  // Value: protects=⌥⌘C/W/R switch the options with Caps Lock on, and only in the box's window;
  // fails_when=an exact flag comparison or a literal character misses the chord; seam=key chords
  func testBoxKeysReadChords() async throws {
    let (presenter, _) = try await makePresenter()
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled],
      backing: .buffered, defer: true)
    let scope = GoToFileScope(repository: .folder("/r"), target: terminal("zsh"), root: "/r")
    presenter.toggle(in: window, scope: scope, seed: { _ in nil }, open: { _, _, _ in })
    defer { presenter.close() }
    let model = try XCTUnwrap(presenter.model)
    func chord(_ keyCode: Int, _ character: String, _ flags: NSEvent.ModifierFlags) -> KeyChord {
      KeyChord(keyCode: keyCode, flags: flags, unshifted: character)!
    }
    let capsLock: NSEvent.ModifierFlags = [.command, .option, .capsLock]
    XCTAssertTrue(presenter.handleBoxKey(chord(kVK_ANSI_C, "C", capsLock), in: window))
    XCTAssertTrue(presenter.handleBoxKey(chord(kVK_ANSI_W, "w", [.command, .option]), in: window))
    XCTAssertTrue(presenter.handleBoxKey(chord(kVK_ANSI_R, "R", capsLock), in: window))
    XCTAssertEqual([model.caseSensitive, model.wholeWord, model.regex], [true, true, true])
    XCTAssertFalse(
      presenter.handleBoxKey(chord(kVK_ANSI_C, "c", [.command, .option, .shift]), in: window))
    XCTAssertFalse(presenter.handleBoxKey(chord(kVK_ANSI_C, "c", [.command, .option]), in: nil))
    XCTAssertTrue(model.caseSensitive)
  }
}
