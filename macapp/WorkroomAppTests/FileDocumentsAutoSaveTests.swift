import Defaults
import TextEngine
import XCTest

@testable import Workroom

/// Auto save (#931): when each mode saves, what After Delay spares, and what a close or a file
/// changed on disk holds back.
@MainActor
final class FileDocumentsAutoSaveTests: FileDocumentsTestCase {
  func testAutoSaveIsOffWithADefaultDelayOfOneSecond() {
    Defaults.reset(.editorAutoSave, .editorAutoSaveDelay)
    XCTAssertEqual(FileAutoSave.current, FileAutoSave(mode: .off, delay: .milliseconds(1000)))
  }

  /// After Delay waits for the delay after the last edit, not the first, and saves once. Typing
  /// goes on past the delay with gaps 3 s shorter than it, so a busy runner can't save between.
  func testAfterDelaySavesOncePausedAfterTheLastEdit() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .milliseconds(3500))
    let document = await open("a.txt", documents, root, location)
    for _ in 0..<9 {
      document.edit(in: NSRange(location: 0, length: 0), with: "1")
      try await Task.sleep(for: .milliseconds(500))
    }
    XCTAssertEqual(
      try disk("a.txt", in: root), "one\n",
      "unsaved 4 s into typing: each edit moves the 3.5 s delay on")
    XCTAssertTrue(document.isDirty)

    let clean = await waitUntil { await !document.isDirty }
    XCTAssertTrue(clean)
    XCTAssertEqual(try disk("a.txt", in: root), "111111111one\n")
    XCTAssertEqual(documents.saveCount(document.key), 1)
  }

  /// An auto save while typing spares the caret's line; an explicit save applies the rules in
  /// full.
  func testAfterDelaySparesTheCaretLine() async throws {
    Defaults[.editorTrimTrailingWhitespace] = true
    Defaults[.editorInsertFinalNewline] = true
    defer { Defaults.reset(.editorTrimTrailingWhitespace, .editorInsertFinalNewline) }
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a  \nb  ".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .milliseconds(200))
    let document = await open("a.txt", documents, root, location)
    let view = View(document)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    view.textView.selectionManager.setSelectedRange(NSRange(location: 4, length: 0))

    let clean = await waitUntil { await !document.isDirty }
    XCTAssertTrue(clean)
    XCTAssertEqual(try disk("a.txt", in: root), "xa  \nb\n")
    XCTAssertEqual(document.text as String, "xa  \nb\n")

    // ⌘S on the clean buffer finishes what the auto save spared.
    XCTAssertTrue(document.hasSomethingToSave)
    await saved(document)
    XCTAssertEqual(try disk("a.txt", in: root), "xa\nb\n")
    XCTAssertFalse(document.hasSomethingToSave)

    document.edit(in: NSRange(location: 0, length: 0), with: "y")
    await saved(document)
    XCTAssertEqual(try disk("a.txt", in: root), "yxa\nb\n")
  }

  /// Leaving a file (a focus or window change) finishes the rules After Delay spared it.
  func testLeavingAFileFinishesWhatAnAutoSaveSpared() async throws {
    Defaults[.editorTrimTrailingWhitespace] = true
    Defaults[.editorInsertFinalNewline] = true
    defer { Defaults.reset(.editorTrimTrailingWhitespace, .editorInsertFinalNewline) }
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .milliseconds(200))
    let document = await open("a.txt", documents, root, location)
    let view = View(document)
    func typeAndPause(_ string: String) async {
      let end = document.length
      document.edit(in: NSRange(location: end, length: 0), with: string)
      view.textView.selectionManager.setSelectedRange(
        NSRange(location: end + (string as NSString).length, length: 0))
      _ = await waitUntil { await !document.isDirty && document.sparedRevision != nil }
    }

    await typeAndPause("b ")
    XCTAssertEqual(try disk("a.txt", in: root), "ab ", "spared while typing")
    document.autoSave(.focusChange)
    await document.saveSettled()
    XCTAssertEqual(try disk("a.txt", in: root), "ab\n")
    XCTAssertFalse(document.hasSomethingToSave)

    await typeAndPause("c ")
    XCTAssertEqual(try disk("a.txt", in: root), "ab\nc ")
    documents.autoSaveAll(.windowChange)
    await document.saveSettled()
    XCTAssertEqual(try disk("a.txt", in: root), "ab\nc\n")
  }

  /// ⌘S while an auto save that spares the caret's line is writing: the rules in full follow it.
  func testASaveDuringAnAutoSaveAppliesTheRulesInFull() async throws {
    Defaults[.editorTrimTrailingWhitespace] = true
    Defaults[.editorInsertFinalNewline] = true
    defer { Defaults.reset(.editorTrimTrailingWhitespace, .editorInsertFinalNewline) }
    let (gate, release) = AsyncStream<Void>.makeStream()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one".utf8)], route: .local, writeGate: gate)
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .milliseconds(200))
    let document = await open("a.txt", documents, root, location)
    let view = View(document)
    document.edit(in: NSRange(location: 3, length: 0), with: " ")
    view.textView.selectionManager.setSelectedRange(NSRange(location: 4, length: 0))

    let writing = await waitUntil { await document.writesStarted == 1 }
    XCTAssertTrue(writing)
    document.save()
    release.finish()
    let clean = await waitUntil { await !document.isDirty && !document.isSaving }
    XCTAssertTrue(clean)
    XCTAssertEqual(try disk("a.txt", in: root), "one\n")
  }

  /// A composition in an input method holds After Delay's save: the rules would move the text
  /// from under it. Once it is committed, the save follows.
  func testAfterDelayWaitsForAComposition() async throws {
    Defaults[.editorTrimTrailingWhitespace] = true
    defer { Defaults.reset(.editorTrimTrailingWhitespace) }
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a \nZ".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .milliseconds(200))
    let document = await open("a.txt", documents, root, location)
    let view = View(document)
    view.textView.selectionManager.setSelectedRange(NSRange(location: 3, length: 0))
    view.textView.setMarkedText(
      "あ", selectedRange: NSRange(location: 1, length: 0),
      replacementRange: NSRange(location: NSNotFound, length: 0))
    XCTAssertTrue(view.textView.hasMarkedText())

    try await Task.sleep(for: .seconds(1))
    XCTAssertEqual(try disk("a.txt", in: root), "a \nZ", "nothing saves mid-composition")
    XCTAssertEqual(view.textView.markedRange(), NSRange(location: 3, length: 1))

    view.textView.insertText("あ", replacementRange: NSRange(location: NSNotFound, length: 0))
    let clean = await waitUntil { await !document.isDirty }
    XCTAssertTrue(clean)
    XCTAssertEqual(try disk("a.txt", in: root), "a\nあZ")
  }

  /// After Delay's save, held while a close asks, follows once the close is cancelled.
  func testAfterDelaySavesAfterACancelledClose() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .milliseconds(200))
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    let decided = await FileCloseGuard.decide([.init(document: a)], for: .close) { _ in
      try? await Task.sleep(for: .seconds(1))
      return .cancel
    }
    XCTAssertNil(decided)
    XCTAssertEqual(try disk("a.txt", in: root), "a\n", "held while the question was up")
    let clean = await waitUntil { await !a.isDirty }
    XCTAssertTrue(clean)
    XCTAssertEqual(try disk("a.txt", in: root), "1a\n")
  }

  /// A file changed on disk isn't auto saved; `b`, edited beside it, shows the delay ran out.
  func testAutoSaveSkipsAFileChangedOnDisk() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8), "b.txt": Data("b\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "1")
    try write("other\n", to: "a.txt", in: root)
    await document.checkDisk()
    guard case .changed = document.disk else {
      return XCTFail("changed on disk: \(document.disk)")
    }

    // On only now, so the first edit's timer can't race the check.
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .milliseconds(200))
    document.edit(in: NSRange(location: 0, length: 0), with: "2")
    b.edit(in: NSRange(location: 0, length: 0), with: "2")
    let bSaved = await waitUntil { await !b.isDirty }
    XCTAssertTrue(bSaved)
    await document.saveSettled()
    XCTAssertEqual(try disk("a.txt", in: root), "other\n")
    XCTAssertTrue(document.isDirty)
  }

  func testFocusAndWindowTriggersFollowTheMode() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8), "b.txt": Data("b\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)

    documents.autoSave = FileAutoSave(mode: .onWindowChange, delay: .seconds(1))
    for document in [a, b] { document.edit(in: NSRange(location: 0, length: 0), with: "1") }
    a.autoSave(.focusChange)
    await a.saveSettled()
    XCTAssertTrue(a.isDirty, "On Window Change doesn't save on a focus change")
    XCTAssertEqual(try disk("a.txt", in: root), "a\n")
    documents.autoSaveAll(.windowChange)
    await a.saveSettled()
    await b.saveSettled()
    XCTAssertFalse(a.isDirty)
    XCTAssertFalse(b.isDirty)
    XCTAssertEqual(try disk("a.txt", in: root), "1a\n")
    XCTAssertEqual(try disk("b.txt", in: root), "1b\n")

    documents.autoSave.mode = .onFocusChange
    a.edit(in: NSRange(location: 0, length: 0), with: "2")
    a.autoSave(.focusChange)
    await a.saveSettled()
    XCTAssertFalse(a.isDirty)
    XCTAssertEqual(try disk("a.txt", in: root), "21a\n")

    a.edit(in: NSRange(location: 0, length: 0), with: "3")
    documents.autoSave = FileAutoSave(mode: .afterDelay, delay: .seconds(60))
    documents.autoSaveAll(.windowChange)
    await a.saveSettled()
    XCTAssertTrue(a.isDirty, "After Delay doesn't save on a window change")
    XCTAssertEqual(try disk("a.txt", in: root), "21a\n")
  }

  func testOnFocusChangeCloseSavesWithoutAsking() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .onFocusChange, delay: .seconds(1))
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    var asked: [FileCloseGuard.Question] = []
    let closes = await FileCloseGuard.resolve([.init(document: a)], documents: documents) {
      asked.append($0)
      return .cancel
    }
    XCTAssertTrue(closes)
    XCTAssertEqual(asked, [])
    XCTAssertEqual(try disk("a.txt", in: root), "1a\n")
  }

  /// A file deleted on disk is asked about on an On Focus Change close, not created again.
  func testOnFocusChangeCloseAsksAboutAFileDeletedOnDisk() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .onFocusChange, delay: .seconds(1))
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    try FileManager.default.removeItem(at: root.appendingPathComponent("a.txt"))
    await a.checkDisk()
    XCTAssertEqual(a.disk, .deleted)
    var asked: [FileCloseGuard.Question] = []
    let closes = await FileCloseGuard.resolve([.init(document: a)], documents: documents) {
      asked.append($0)
      return .cancel
    }
    XCTAssertFalse(closes)
    XCTAssertEqual(asked, [.unsaved(name: "a.txt", purpose: .close)])
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
  }

  /// Deleted on disk before the watch says so: the close's save finds it gone and asks, rather
  /// than create it again.
  func testOnFocusChangeCloseAsksAboutAFileDeletedAsItSaves() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .onFocusChange, delay: .seconds(1))
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    try FileManager.default.removeItem(at: root.appendingPathComponent("a.txt"))
    var asked: [FileCloseGuard.Question] = []
    let closes = await FileCloseGuard.resolve([.init(document: a)], documents: documents) {
      asked.append($0)
      return .cancel
    }
    XCTAssertFalse(closes)
    XCTAssertEqual(asked, [.unsaved(name: "a.txt", purpose: .close)])
    XCTAssertEqual(a.disk, .deleted)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
  }

  /// The negative control for a close's saves: a question up holds auto save off, so Don't Save
  /// still discards.
  func testAutoSaveHoldsOffWhileACloseAsks() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    documents.autoSave = FileAutoSave(mode: .onFocusChange, delay: .seconds(1))
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    let discarding = await FileCloseGuard.decide(
      [.init(document: a)], for: .delete(project: false)
    ) { _ in
      XCTAssertTrue(a.isClosing)
      a.autoSave(.focusChange)
      XCTAssertFalse(a.isSaving)
      return .dontSave
    }
    XCTAssertEqual(discarding, [a.key])
    XCTAssertFalse(a.isClosing)
    XCTAssertEqual(try disk("a.txt", in: root), "a\n")

    // Until the delete discards it, a window change leaves the dropped changes alone.
    documents.autoSaveAll(.windowChange)
    a.autoSave(.focusChange)
    XCTAssertFalse(a.isSaving)
    XCTAssertEqual(try disk("a.txt", in: root), "a\n")
    // A failed delete keeps the buffer: an edit wants it again.
    a.edit(in: NSRange(location: 0, length: 0), with: "2")
    a.autoSave(.focusChange)
    await a.saveSettled()
    XCTAssertEqual(try disk("a.txt", in: root), "21a\n")
  }
}
