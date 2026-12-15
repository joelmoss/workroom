import XCTest

@testable import Workroom

/// Unit tests for the pure in-file find matcher (`FileFind.matches`) and the observable model's
/// navigation/highlight logic. The rendering + scroll-to-match live in `PlainFileViewer` and are
/// covered by manual QA.
final class FileFindTests: XCTestCase {

  // MARK: FileFind.matches

  func testEmptyNeedleHasNoMatches() {
    XCTAssertTrue(FileFind.matches(in: ["abc"], needle: "").isEmpty)
  }

  func testCaseInsensitiveAcrossLinesInDocumentOrder() {
    let lines = ["Foo bar", "no hit", "food FOO"]
    let matches = FileFind.matches(in: lines, needle: "foo")
    XCTAssertEqual(
      matches,
      [
        FileFindMatch(line: 0, range: 0..<3),  // "Foo"
        FileFindMatch(line: 2, range: 0..<3),  // "food" → "foo"
        FileFindMatch(line: 2, range: 5..<8),  // "FOO"
      ])
  }

  func testMultipleHitsOnOneLineDoNotOverlapOrLoop() {
    // Overlapping pattern: "aa" in "aaaa" → non-overlapping hits at 0 and 2.
    let matches = FileFind.matches(in: ["aaaa"], needle: "aa")
    XCTAssertEqual(
      matches, [FileFindMatch(line: 0, range: 0..<2), FileFindMatch(line: 0, range: 2..<4)])
  }

  func testRangesAreCharacterOffsetsNotBytes() {
    // A multibyte prefix must not shift the offsets off — "é" is one Character.
    let matches = FileFind.matches(in: ["é foo"], needle: "foo")
    XCTAssertEqual(matches, [FileFindMatch(line: 0, range: 2..<5)])
  }

  func testMatchesStopAtCap() {
    // A one-char needle repeated past the cap yields exactly `matchCap` matches, never more — so a
    // one-character search in a huge file can't produce an unbounded list.
    let line = String(repeating: "a", count: FileFind.matchCap + 100)
    XCTAssertEqual(FileFind.matches(in: [line], needle: "a").count, FileFind.matchCap)
  }

  // MARK: FileFindModel

  @MainActor func testModelComputesSummaryAndNavigatesWithWrap() {
    let model = FileFindModel()
    model.setSource(["foo", "foo foo"])
    model.open()
    model.setNeedle("foo")
    XCTAssertEqual(model.matches.count, 3)
    XCTAssertEqual(model.current, 0)
    XCTAssertEqual(model.summary, "1/3")

    model.next()
    XCTAssertEqual(model.current, 1)
    XCTAssertEqual(model.summary, "2/3")

    model.previous()
    model.previous()  // wrap from 0 → last
    XCTAssertEqual(model.current, 2)
    XCTAssertEqual(model.summary, "3/3")
  }

  /// A search that stops at the cap says there are more: "1/5,000+", not "1/5000" as if it were
  /// every match in the file.
  @MainActor func testASummaryAtTheCapSaysThereAreMore() {
    let model = FileFindModel()
    model.setSource([String(repeating: "a", count: FileFind.matchCap + 100)])
    model.open()
    model.setNeedle("a")
    XCTAssertEqual(model.summary, "1/\(FileFind.matchCap.formatted())+")

    model.setSource([String(repeating: "a", count: FileFind.matchCap - 1)])
    XCTAssertEqual(model.summary, "1/\((FileFind.matchCap - 1).formatted())", "under it, the count")
  }

  @MainActor func testNoMatchesSummaryAndHighlights() {
    let model = FileFindModel()
    model.setSource(["hello"])
    model.open()
    model.setNeedle("zzz")
    XCTAssertFalse(model.hasMatches)
    XCTAssertEqual(model.summary, "No results")
    XCTAssertTrue(model.highlights(onLine: 0).isEmpty)
  }

  @MainActor func testHighlightsMarkCurrentMatch() {
    let model = FileFindModel()
    model.setSource(["foo foo"])
    model.open()
    model.setNeedle("foo")
    let line0 = model.highlights(onLine: 0)
    XCTAssertEqual(line0.count, 2)
    XCTAssertTrue(line0[0].isCurrent)  // current == 0
    XCTAssertFalse(line0[1].isCurrent)
    model.next()
    XCTAssertFalse(model.highlights(onLine: 0)[0].isCurrent)
    XCTAssertTrue(model.highlights(onLine: 0)[1].isCurrent)
  }

  @MainActor func testCloseClearsState() {
    let model = FileFindModel()
    model.setSource(["foo"])
    model.open()
    model.setNeedle("foo")
    model.close()
    XCTAssertFalse(model.isOpen)
    XCTAssertEqual(model.needle, "")
    XCTAssertTrue(model.matches.isEmpty)
    XCTAssertTrue(model.highlights(onLine: 0).isEmpty)
  }

  @MainActor func testHighlightsEmptyWhenClosed() {
    let model = FileFindModel()
    model.setSource(["foo"])
    model.setNeedle("foo")  // matches exist but bar not open
    XCTAssertFalse(model.isOpen)
    XCTAssertTrue(model.highlights(onLine: 0).isEmpty)
  }

  // MARK: A whole file's text (file tabs, #895)

  /// A file tab's matches are its text view's UTF-16 ranges: `😀` is two units, so a match after it
  /// lands two units on, which a Character offset would put one too early.
  func testTextMatchesAreUTF16RangesWithTheirLines() {
    let text = "Foo 😀 bar\nno hit\nfood FOO" as NSString
    let matches = FileFind.matches(in: text, needle: "foo")
    XCTAssertEqual(
      matches.map(\.textRange),
      [
        NSRange(location: 0, length: 3), NSRange(location: 18, length: 3),
        NSRange(location: 23, length: 3),
      ])
    XCTAssertEqual(matches.map(\.line), [0, 2, 2])
    XCTAssertEqual(matches.map(\.range), [0..<3, 0..<3, 5..<8])
    XCTAssertEqual(text.substring(with: matches[2].textRange!), "FOO")
  }

  func testTextMatchesStopAtCapAndIgnoreAnEmptyNeedle() {
    let text = String(repeating: "a", count: FileFind.matchCap + 100) as NSString
    XCTAssertEqual(FileFind.matches(in: text, needle: "a").count, FileFind.matchCap)
    XCTAssertTrue(FileFind.matches(in: text, needle: "").isEmpty)
  }

  func testDistantTextHitsCountOnlyLFAndKeepUTF16Offsets() {
    // Put a surrogate pair across the newline-counting block boundary.
    let prefix =
      String(repeating: "x", count: 8191) + "😀\r\n" + String(repeating: "a\n", count: 5000)
    let text = (prefix + "😀\re\u{301}\nz É\nz") as NSString
    let matches = FileFind.matches(in: text, needle: "é\nz")
    XCTAssertEqual(matches.map(\.line), [5001, 5002])
    XCTAssertEqual(matches.map(\.range), [3..<7, 2..<5])
    XCTAssertEqual(matches.last?.textRange, NSRange(location: text.length - 3, length: 3))
  }

  func testFindAcrossSearchBlocksPreservesUnicodeAndMultilineMatches() {
    let prefix = String(repeating: "x", count: 128 * 1024 - 4)
    let text = (prefix + "É\n😀e\u{301}\nÉ") as NSString
    let matches = FileFind.matches(in: text, needle: "é")
    XCTAssertEqual(matches.map(\.line), [0, 1, 2])
    XCTAssertEqual(matches.map(\.range), [prefix.count..<(prefix.count + 1), 2..<4, 0..<1])
    let across = FileFind.matches(in: text, needle: "é\n😀É")
    XCTAssertEqual(across.map(\.textRange), [NSRange(location: prefix.count, length: 6)])
  }

  @MainActor func testDocumentSearchTakesAnImmutableRevisionAndKeepsTheSelectedHitOnEdit() async {
    let document = FileDocument(
      key: .init(directory: "/", path: "notes.txt", location: nil), owner: nil)
    let model = FileFindModel()
    model.setSource(document: document, key: "notes")
    let generation = model.sourceGeneration
    document.edit(in: NSRange(0..<0), with: "foo foo")
    model.open()
    model.setNeedle("foo")
    // The next edit arrives before the first search publishes.
    document.edit(in: NSRange(0..<0), with: "😀\n")
    await model.pendingSearch?.value
    XCTAssertEqual(model.matches.map(\.textRange), [NSRange(0..<3), NSRange(4..<7)])
    model.next()
    model.updateSource(document: document, key: "notes")
    await model.pendingSearch?.value
    XCTAssertEqual(model.sourceGeneration, generation)
    XCTAssertEqual(model.editGeneration, 1)
    XCTAssertEqual(model.currentMatch?.textRange, NSRange(7..<10))

    model.close()
    document.edit(in: NSRange(0..<document.length), with: "no hits")
    model.open()
    model.setNeedle("foo")
    await model.pendingSearch?.value
    XCTAssertTrue(model.matches.isEmpty, "reopening reads edits made while closed")
  }

  @MainActor func testChangingSourceAndClosingCancelTheWorkerBeforeItCanPublish() async throws {
    let document = FileDocument(
      key: .init(directory: "/", path: "notes.txt", location: nil), owner: nil)
    document.edit(in: NSRange(0..<0), with: "foo")
    let model = FileFindModel()
    model.open()
    model.setSource(text: "foo foo", key: "other")
    model.setNeedle("foo")
    let other = try XCTUnwrap(model.pendingSearch)
    model.updateSource(document: document, key: "notes")
    XCTAssertTrue(other.isCancelled)
    XCTAssertEqual(model.sourceKey, AnyHashable("notes"))
    let first = try XCTUnwrap(model.pendingSearch)
    document.edit(in: NSRange(0..<0), with: "foo ")
    model.updateSource(document: document, key: "notes")
    XCTAssertTrue(first.isCancelled)
    let edited = try XCTUnwrap(model.pendingSearch)
    model.close()
    XCTAssertTrue(edited.isCancelled)
    model.setSource(["😀foo"])
    model.open()
    model.setNeedle("foo")
    await other.value
    await first.value
    await edited.value
    XCTAssertEqual(model.matches, [FileFindMatch(line: 0, range: 1..<4)])
    XCTAssertNil(model.sourceKey)
  }

  /// A file tab hands over its whole text, and the search runs off the main thread: the model
  /// publishes the matches when it ends.
  @MainActor func testModelSearchesAWholeTextOffTheMainThread() async {
    let model = FileFindModel()
    model.setSource(text: "foo\nFoo foo")
    model.open()
    model.setNeedle("foo")
    await model.pendingSearch?.value
    XCTAssertEqual(model.matches.count, 3)
    XCTAssertEqual(model.summary, "1/3")
    XCTAssertEqual(model.currentMatch?.textRange, NSRange(location: 0, length: 3))
    model.next()
    XCTAssertEqual(model.currentMatch?.textRange, NSRange(location: 4, length: 3))

    // A newer needle wins over a search still running for an older one.
    model.setNeedle("fo")
    model.setNeedle("zzz")
    await model.pendingSearch?.value
    XCTAssertEqual(model.summary, "No results")
  }

  /// Return in the find field commits its text, which sets the same needle again before it goes
  /// to the next match: that's no new search, or its end would put the current match back on
  /// the first and draw the matches again (a flash, and Return never moving on).
  @MainActor func testTheSameNeedleAgainKeepsTheCurrentMatch() async {
    let model = FileFindModel()
    model.setSource(text: "foo foo foo")
    model.open()
    model.setNeedle("foo")
    await model.pendingSearch?.value
    model.next()
    model.setNeedle("foo")
    model.next()
    await model.pendingSearch?.value
    XCTAssertEqual(model.summary, "3/3")
  }

  /// Another text drops the last one's matches at once: their offsets mean nothing in it, and a
  /// file tab shown before the new search ends would scroll to them.
  @MainActor func testANewTextDropsTheLastTextsMatchesAtOnce() async {
    let model = FileFindModel()
    model.setSource(text: "xx foo")
    model.open()
    model.setNeedle("foo")
    await model.pendingSearch?.value
    XCTAssertEqual(model.matches.count, 1)

    model.setSource(text: "foo here, and foo")
    XCTAssertTrue(model.matches.isEmpty, "none of the last text's matches")
    await model.pendingSearch?.value
    XCTAssertEqual(model.matches.map(\.textRange), [NSRange(0..<3), NSRange(14..<17)])
  }

  /// `sourceGeneration` must bump on EVERY `setSource` call, even when the new content happens to
  /// produce array-equal `matches`/`current` to what was there before — that's exactly the case a
  /// consumer needing an unambiguous "content changed" signal (`DiffViewer`'s scroll-to-match) can't
  /// get from `onChange(of: matches)`/`onChange(of: current)` alone, since SwiftUI's `onChange` only
  /// fires on an actual VALUE difference.
  @MainActor func testSourceGenerationBumpsOnEverySetSourceEvenWhenMatchesAreEqual() {
    let model = FileFindModel()
    model.setSource(["foo"])
    model.open()
    model.setNeedle("foo")
    let generationAfterFirstSource = model.sourceGeneration
    let matchesAfterFirstSource = model.matches

    // A different "file" whose content happens to produce an identical match set.
    model.setSource(["foo"])
    XCTAssertEqual(model.matches, matchesAfterFirstSource)
    XCTAssertGreaterThan(model.sourceGeneration, generationAfterFirstSource)
  }
}
