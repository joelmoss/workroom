import AppKit
import DesignSystem
import SwiftUI
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

extension TextView {
  /// Publication is only the first step. Wait for the viewport query to reach the draw table.
  @MainActor
  func waitForColour(
    _ expected: NSColor, at offset: Int, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let table = layoutManager.colourTable
    let deadline = ContinuousClock.now + .seconds(5)
    while table.colour(at: offset) != expected, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(table.colour(at: offset), expected, file: file, line: line)
  }
}

@MainActor
final class FileDocumentsTests: XCTestCase {
  private let source = "let n = 1\n"

  func testParsingAdaptsToCostAndGroupsFastTypingUntilAPause() {
    var pacing = Workroom.FileDocument.ParsePacing()
    let start = ContinuousClock.now
    let length = 1_800_000
    let initial = pacing.delay(length: length, at: start)
    pacing.record(.milliseconds(5))
    let cheap = pacing.delay(length: length, at: start + .seconds(1))
    XCTAssertLessThan(cheap, initial)
    let burst = pacing.delay(length: length, at: start + .milliseconds(1060))
    XCTAssertGreaterThan(burst, .milliseconds(60))
    XCTAssertEqual(pacing.delay(length: length, at: start + .seconds(2)), cheap)
    pacing.record(.milliseconds(90))
    XCTAssertGreaterThan(pacing.delay(length: length, at: start + .seconds(3)), cheap)
    XCTAssertGreaterThan(
      pacing.delay(length: length, at: start + .milliseconds(3125)), .milliseconds(125))
  }

  func testModerateTypingWaitsOnlyWhenHighlightingWouldMissTheNextKey() {
    let length = 7_800_000
    let start = ContinuousClock.now
    for interval in stride(from: 150, through: 250, by: 25) {
      let gap = Duration.milliseconds(interval)
      var pacing = Workroom.FileDocument.ParsePacing()
      let isolated = pacing.delay(length: length, at: start)
      // The first few keys can arrive before there's a completed parse to learn from.
      XCTAssertGreaterThan(pacing.delay(length: length, at: start + gap), gap)
      pacing.record(.milliseconds(175))
      XCTAssertEqual(pacing.delay(length: length, at: start + .seconds(1)), isolated)
      XCTAssertGreaterThan(pacing.delay(length: length, at: start + .seconds(1) + gap), gap)

      var fast = Workroom.FileDocument.ParsePacing()
      fast.record(.milliseconds(55))
      let pause = fast.delay(length: length, at: start)
      XCTAssertLessThan(pause + .milliseconds(55), gap)
      XCTAssertEqual(fast.delay(length: length, at: start + gap), pause)
    }
  }

  private func open(_ name: String, in documents: FileDocuments) -> Workroom.FileDocument {
    let document = documents.document(for: .init(directory: "/", path: name, location: nil))
    document.apply(FileContents(data: Data(source.utf8), access: .writable))
    return document
  }

  func testHiddenTreesUseOneBudgetAcrossCleanAndDirtyBuffers() async throws {
    let documents = FileDocuments(syntaxBudget: 2 * source.utf16.count)
    let listener = FileTextView.Coordinator()
    func visit(_ name: String, edit: Bool = false) async throws -> Workroom.FileDocument {
      let document = open(name, in: documents)
      let view = TextView(string: source)
      document.attach(view, listener: listener)
      defer { document.detach(view) }
      if edit { document.edit(in: NSRange(location: 8, length: 1), with: "2") }
      try await document.waitForParse(name)
      return document
    }

    let first = try await visit("first.swift")
    let dirty = try await visit("dirty.swift", edit: true)
    let hot = try XCTUnwrap(first.syntax)
    XCTAssertNotNil(dirty.syntax)
    // Return to the first file before opening a third. Its parse stays hot.
    XCTAssertTrue(documents.document(for: first.key) === first)
    let third = try await visit("third.swift")
    XCTAssertTrue(first.syntax === hot)
    XCTAssertNotNil(third.syntax)
    XCTAssertNil(dirty.syntax)
    XCTAssertNil(dirty.parseSeed)
    XCTAssertTrue(documents.existing(dirty.key) === dirty)
    XCTAssertTrue(dirty.isDirty)
    XCTAssertEqual(dirty.snapshot, "let n = 2\n")
  }

  func testLastSplitLeavingChargesTheSeedBeforeDeletionAndCancelsTheReparse() async throws {
    let documents = FileDocuments(syntaxBudget: source.utf16.count - 1)
    let file = open("split.swift", in: documents)
    defer { documents.discard(file.key) }
    let first = TextView(string: source)
    let second = TextView(string: source)
    let listener = FileTextView.Coordinator()
    file.attach(first, listener: listener)
    file.attach(second, listener: listener)
    file.detach(first)
    try await file.waitForParse("the remaining split")
    file.edit(in: NSRange(location: 0, length: 8), with: "")
    XCTAssertNotNil(file.parseSeed)
    let reparse = try XCTUnwrap(file.parse)
    XCTAssertLessThan(file.length, documents.syntaxBudget)
    file.detach(second)
    XCTAssertNil(file.parseSeed, "the previous tree is larger than the text left behind")
    XCTAssertTrue(reparse.isCancelled)
    await reparse.value
    XCTAssertNil(file.syntax, "the cancelled reparse must not repopulate the cache")
    file.attach(second, listener: listener)
    defer { file.detach(second) }
    try await file.waitForParse("return after deleting the declaration")
    XCTAssertEqual(file.syntax?.utf16Length, file.length)
  }

  func testParkedEditorRecoloursAnEditAfterLosingItsTreeWithoutLosingSelectionOrUndo()
    async throws
  {
    let documents = FileDocuments(syntaxBudget: 0)
    let file = open("cached.swift", in: documents)
    let tab = UUID()
    let tokens = ThemeTokens(preview: nil)
    let editor = FileTextView(
      document: file, isEditable: true, typography: .defaults, tokens: tokens,
      themeGeneration: 0, label: file.key.path, find: FileFindModel(), findKey: tab,
      isFocused: true, tabID: tab)
    let host = NSHostingView(rootView: AnyView(editor.themeTokensRoot()))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    func hide() {
      host.rootView = AnyView(EmptyView())
      host.layoutSubtreeIfNeeded()
    }
    defer {
      hide()
      TerminalTabs.shared.fileEditors.remove(tab)
      documents.discard(file.key)
    }
    host.layoutSubtreeIfNeeded()
    let container = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    let view = container.textView
    view.layout()
    try await file.waitForParse("the original declaration")
    try await view.waitForColour(XCTUnwrap(tokens.syntaxByCategory[.keyword]), at: 0)
    view.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    view.insertText("// ")
    let selection = NSRange(location: 3, length: 3)
    view.selectionManager.setSelectedRange(selection)
    hide()
    XCTAssertNil(file.parseSeed)
    XCTAssertTrue(file.isDirty)

    host.rootView = AnyView(editor.themeTokensRoot())
    host.layoutSubtreeIfNeeded()
    XCTAssertTrue(host.firstSubview(of: FileTextContainerView.self) === container)
    // The old keyword moved with its text. The new parse must replace that colour too.
    view.layout()
    try await file.waitForParse("the commented-out declaration")
    try await view.waitForColour(
      XCTUnwrap(tokens.syntaxByCategory[.comment]), at: selection.location)
    XCTAssertEqual(view.selectionManager.textSelections.map(\.range), [selection])
    view.undoManager?.undo()
    XCTAssertEqual(file.snapshot, source)
    XCTAssertFalse(file.isDirty)
  }
}
