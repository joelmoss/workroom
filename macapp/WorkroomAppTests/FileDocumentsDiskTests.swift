import TextEngine
import WorkroomGit
import WorkroomVCS
import XCTest

@testable import Workroom

/// Changes on disk under an open buffer (#897): reloads, conflicts, deleted files and lost access.
@MainActor
final class FileDocumentsDiskTests: FileDocumentsTestCase {
  func testReturnFollowsExternalLineEndingConversionsAndTheirUndo() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\ntwo\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let first = View(document)
    let second = View(document)
    try write("one\r\ntwo\r\n", to: "a.txt", in: root)
    await document.checkDisk()
    XCTAssertEqual(first.textView.lineEnding, .carriageReturnLineFeed)
    second.textView.perform(NSSelectorFromString("undo:"), with: nil)
    XCTAssertEqual(first.textView.lineEnding, .lineFeed)
    XCTAssertEqual(second.textView.lineEnding, .lineFeed)
    first.textView.perform(NSSelectorFromString("redo:"), with: nil)
    // A cached tab reattaches this view without calling setText again.
    document.detach(second.textView)
    document.attach(second.textView, listener: second)
    second.textView.selectionManager.setSelectedRange(NSRange(location: 3, length: 0))
    second.textView.insertNewline(nil)
    await saved(document)
    XCTAssertEqual(
      try Data(contentsOf: root.appendingPathComponent("a.txt")), Data("one\r\n\r\ntwo\r\n".utf8))
  }

  func testACleanBufferReloadsWhenItsFileChangesAndUndoBringsTheOldTextBack() async throws {
    for route in [Route.local, .host] {
      let (documents, root, location) = try await documents(
        ["a.txt": Data("one\ntwo\nthree\n".utf8)], route: route)
      let document = await open("a.txt", documents, root, location)
      let view = View(document)
      view.textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))

      try write("one\nTWO\nthree\n", to: "a.txt", in: root)
      let reloaded = await waitUntil { document.text as String == "one\nTWO\nthree\n" }
      XCTAssertTrue(reloaded, "\(route): a clean buffer takes the file")
      XCTAssertEqual(view.textView.string, "one\nTWO\nthree\n")
      XCTAssertFalse(document.isDirty)
      XCTAssertEqual(document.disk, .inStep)
      XCTAssertEqual(
        view.textView.selectionManager.textSelections.map(\.range),
        [NSRange(location: 1, length: 0)], "\(route): the caret before the change stays")
      XCTAssertEqual(document.edits, 0, "a reload isn't an edit: a preview tab stays one")

      view.textView.perform(NSSelectorFromString("undo:"), with: nil)
      XCTAssertEqual(document.text as String, "one\ntwo\nthree\n", "\(route): undo brings it back")
      XCTAssertTrue(document.isDirty, "\(route): the old text isn't what is on disk")
      XCTAssertEqual(document.disk, .inStep, "undoing a reload asks nothing")
      withExtendedLifetime(view) {}
    }
  }

  func testADirtyBufferWhoseFileChangesIsChangedOnDiskUntilReloadOrKeepMine() async throws {
    for route in [Route.local, .host] {
      let (documents, root, location) = try await documents(
        ["a.txt": Data("one\n".utf8)], route: route)
      let document = await open("a.txt", documents, root, location)
      let view = View(document)
      document.edit(in: NSRange(location: 0, length: 0), with: "mine ")

      try write("theirs\n", to: "a.txt", in: root)
      let theirs = FileContents.sha256(of: Data("theirs\n".utf8))
      let changed = await waitUntil { document.disk == .changed(theirs) }
      XCTAssertTrue(changed, "\(route): \(document.disk)")
      XCTAssertEqual(document.text as String, "mine one\n", "a dirty buffer is never reloaded")
      XCTAssertEqual(document.diskText, "theirs\n", "what Compare shows")

      await document.reloadFromDisk()?.value
      XCTAssertEqual(document.text as String, "theirs\n")
      XCTAssertFalse(document.isDirty)
      XCTAssertEqual(document.disk, .inStep)
      view.textView.perform(NSSelectorFromString("undo:"), with: nil)
      XCTAssertEqual(document.text as String, "mine one\n", "\(route): Reload can be undone")
      XCTAssertEqual(document.disk, .inStep, "and the banner doesn't come back")

      // Keep Mine: the next save replaces the file without asking.
      try write("again\n", to: "a.txt", in: root)
      let again = FileContents.sha256(of: Data("again\n".utf8))
      _ = await waitUntil { document.disk == .changed(again) }
      document.keepMine()
      XCTAssertEqual(document.disk, .inStep)
      await saved(document)
      XCTAssertNil(document.conflict, "\(route): Keep Mine settled it")
      XCTAssertFalse(document.isDirty)
      XCTAssertEqual(try disk("a.txt", in: root), "mine one\n")
      withExtendedLifetime(view) {}
    }
  }

  /// What the tabs, the sheet and Compare read (#897): the file's disk state, the row reason, the
  /// diff from disk to buffer, and the notice that closes Compare once the change is settled.
  func testAChangedOnDiskBufferIsMarkedForItsTabsSheetAndCompareUntilSettled() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\ntwo\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let key = document.key
    document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    try write("one\n2\n", to: "a.txt", in: root)
    _ = await waitUntil { document.disk != .inStep }
    guard case .changed = documents.diskStates[key] else {
      return XCTFail("the tabs read the change: \(String(describing: documents.diskStates[key]))")
    }
    XCTAssertEqual(FileCloseGuard.diskReason(document), "Changed on disk")

    let raw = try XCTUnwrap(
      TextDiff.unified(
        from: try XCTUnwrap(document.diskText), to: document.text as String, path: "a.txt"))
    let changed = UnifiedDiff.parse(raw).hunks.flatMap(\.lines).filter { $0.kind != .context }
    XCTAssertEqual(
      changed.map(\.text), ["one", "2", "mine one", "two"], "disk on the left, buffer on the right")

    // Filtered by value: the notice boxes the key afresh, which `object:` would compare by identity.
    let ended = expectation(forNotification: FileDocuments.compareEnded, object: nil) {
      $0.object as? FileDocuments.Key == key
    }
    document.keepMine()
    await fulfillment(of: [ended], timeout: 2)
    XCTAssertNil(documents.diskStates[key])
    XCTAssertNil(FileCloseGuard.diskReason(document))
  }

  /// A file that grows past what a tab shows (#897): Compare is off, Keep Mine holds while it
  /// stays that way, and Reload shows the placeholder with nothing left to save.
  func testAFileGrownTooLargeCanBeNeitherComparedNorReloaded() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    let large = String(repeating: "x", count: FileDocument.maxBytes + 1)
    try write(large, to: "a.txt", in: root)
    let changed = await waitUntil { document.disk == .changed(nil) }
    XCTAssertTrue(changed, "\(document.disk)")
    XCTAssertNil(document.diskText, "nothing to compare")

    document.keepMine()
    await document.checkDisk()
    XCTAssertEqual(document.disk, .inStep, "Keep Mine holds while the file stays too large")
    XCTAssertTrue(document.isDirty)

    // Readable again, and changed: Keep Mine no longer holds.
    try write("theirs\n", to: "a.txt", in: root)
    let theirs = FileContents.sha256(of: Data("theirs\n".utf8))
    let readable = await waitUntil { document.disk == .changed(theirs) }
    XCTAssertTrue(readable, "\(document.disk)")
    try write(large, to: "a.txt", in: root)
    let tooLarge = await waitUntil { document.disk == .changed(nil) }
    XCTAssertTrue(tooLarge, "\(document.disk)")
    await document.reloadFromDisk()?.value
    XCTAssertEqual(document.disk, .changed(nil), "Reload is off: it would leave no text to undo to")
    XCTAssertEqual(document.text as String, "mine one\n", "the changes stay")
    XCTAssertTrue(document.isDirty)
  }

  /// A clean buffer whose file grows too large shows the placeholder, and takes the file again
  /// when it comes back as it was (#897 review).
  func testAFileBackFromTooLargeAsItWasShowsItsTextAgain() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    try write(String(repeating: "x", count: FileDocument.maxBytes + 1), to: "a.txt", in: root)
    let large = await waitUntil { document.status == .tooLarge }
    XCTAssertTrue(large)
    try write("one\n", to: "a.txt", in: root)
    let back = await waitUntil { document.status == .ready }
    XCTAssertTrue(back, "\(document.status)")
    XCTAssertEqual(document.text as String, "one\n")
  }

  /// A clean buffer reloaded while no view shows it keeps the edit in its history: the view that
  /// shows it next can undo it (#897 review).
  func testAReloadWithNoViewOpenCanBeUndoneByTheNextView() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\ntwo\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    try write("one\n2\n", to: "a.txt", in: root)
    let reloaded = await waitUntil { document.text as String == "one\n2\n" }
    XCTAssertTrue(reloaded)
    let view = View(document)
    view.textView.perform(NSSelectorFromString("undo:"), with: nil)
    XCTAssertEqual(document.text as String, "one\ntwo\n")
    XCTAssertTrue(document.isDirty, "the old text, unsaved")
    withExtendedLifetime(view) {}
  }

  /// An emoji that changes to one sharing its first UTF-16 unit is replaced whole (#897 review).
  func testADifferenceNeverSplitsASurrogatePair() {
    let (range, replacement) = FileDocument.difference(from: "a😀b", to: "a😁b")
    XCTAssertEqual(range, NSRange(location: 1, length: 2))
    XCTAssertEqual(replacement, "😁")
    let (end, tail) = FileDocument.difference(from: "a😀", to: "b😀")
    XCTAssertEqual(end, NSRange(location: 0, length: 1))
    XCTAssertEqual(tail, "b")
    // Different first units, same second: the shared suffix can't start mid-pair either.
    let (pair, swapped) = FileDocument.difference(from: "x\u{1F600}", to: "x\u{1F400}")
    XCTAssertEqual(pair.length, 2)
    XCTAssertEqual(swapped, "\u{1F400}")
  }

  func testReloadAfterFurtherTypingDiscardsTheOldComparisonAndUndoRestoresTheLatestText()
    async throws
  {
    let prefix = String(repeating: "a", count: 4095)
    let suffix = String(repeating: "b", count: 8192)
    let text = prefix + "😀" + suffix
    let (documents, root, location) = try await documents(["a.txt": Data(text.utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let view = View(document)
    document.edit(in: NSRange(location: 4095, length: 2), with: "😁")
    let disk = prefix + "😇" + suffix
    try write(disk, to: "a.txt", in: root)
    await document.checkDisk()
    XCTAssertEqual(document.diskText, disk)
    document.edit(in: NSRange(location: 0, length: 0), with: "new ")
    let latest = document.snapshot
    await document.reloadFromDisk()?.value
    XCTAssertEqual(view.textView.string, disk)
    XCTAssertFalse(document.isDirty)
    view.textView.perform(NSSelectorFromString("undo:"), with: nil)
    XCTAssertEqual(document.snapshot, latest)
    XCTAssertTrue(document.isDirty)
  }

  func testTypingOrKeepingMineAfterRequestingReloadWinsOverTheComparison() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let start = NSRange(location: 0, length: 0)
    document.edit(in: start, with: "mine ")
    try write("new\n", to: "a.txt", in: root)
    await document.checkDisk()
    document.edit(in: start, with: "still ")
    // No suspension between the click and the edit, so completion must see the new revision.
    let first = try XCTUnwrap(document.reloadFromDisk())
    document.edit(in: start, with: "all ")
    await first.value
    XCTAssertEqual(document.snapshot, "all still mine one\n")
    XCTAssertEqual(document.diskText, "new\n")
    XCTAssertTrue(document.isDirty)

    document.edit(in: start, with: "yes ")
    let second = try XCTUnwrap(document.reloadFromDisk())
    document.keepMine()
    await second.value
    XCTAssertEqual(document.disk, .inStep)
    await saved(document)
    XCTAssertEqual(try disk("a.txt", in: root), "yes all still mine one\n")
  }

  /// Undone back to clean while changed on disk: the bar goes and the buffer takes the file
  /// (#897 review).
  func testUndoingBackToCleanWhileChangedOnDiskTakesTheFile() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let view = View(document)
    view.textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: "mine ")
    try write("theirs\n", to: "a.txt", in: root)
    _ = await waitUntil { document.disk != .inStep }
    view.textView.perform(NSSelectorFromString("undo:"), with: nil)
    let took = await waitUntil { document.text as String == "theirs\n" }
    XCTAssertTrue(took, "\(document.text)")
    XCTAssertEqual(document.disk, .inStep)
    XCTAssertFalse(document.isDirty)
    withExtendedLifetime(view) {}
  }

  /// A tab whose file was gone before it ever loaded keeps saying so, never offering a Save that
  /// can't work (#897 review).
  func testAFileMissingFromTheStartIsNeverDeletedOnDisk() async throws {
    let (documents, root, location) = try await documents([:], route: .local)
    let document = await open("gone.txt", documents, root, location)
    await document.read()
    XCTAssertEqual(document.disk, .inStep)
    XCTAssertNotEqual(document.status, .ready)
  }

  /// Save All before the watch has noticed a delete creates the file, as it does for one known to
  /// be deleted (#897 review).
  func testSavingForACloseCreatesAFileDeletedBeforeTheWatchSaidSo() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    // Removed with no watch event yet delivered: the buffer still thinks it is in step.
    try FileManager.default.removeItem(at: root.appendingPathComponent("a.txt"))
    let reasons = await FileCloseGuard.saveAll([document]) { _ in .save }
    XCTAssertEqual(reasons, [:])
    XCTAssertEqual(try disk("a.txt", in: root), "mine one\n")
  }

  func testKeepMineHoldsOnlyUntilTheFileChangesAgain() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    try write("theirs\n", to: "a.txt", in: root)
    _ = await waitUntil { document.disk != .inStep }
    document.keepMine()
    try write("later\n", to: "a.txt", in: root)
    let later = FileContents.sha256(of: Data("later\n".utf8))
    let back = await waitUntil { document.disk == .changed(later) }
    XCTAssertTrue(back, "a later change brings the banner back")
    await saved(document)
    XCTAssertEqual(document.conflict, later, "and the save asks again")
    XCTAssertEqual(try disk("a.txt", in: root), "later\n")
  }

  func testAFileChangedToTheBuffersTextMakesItClean() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 3), with: "two")
    try write("two\n", to: "a.txt", in: root)
    let clean = await waitUntil { !document.isDirty }
    XCTAssertTrue(clean, "\(document.disk)")
    XCTAssertEqual(document.disk, .inStep)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    await saved(document)
    XCTAssertNil(document.conflict, "the file's new hash is the save's guard")
    XCTAssertEqual(try disk("a.txt", in: root), "xtwo\n")
  }

  func testADeletedFileKeepsItsBufferAndASaveCreatesItAgain() async throws {
    for route in [Route.local, .host] {
      let (documents, root, location) = try await documents(
        ["lib/clean.txt": Data("c\n".utf8), "lib/dirty.txt": Data("d\n".utf8)], route: route)
      let clean = await open("lib/clean.txt", documents, root, location)
      let dirty = await open("lib/dirty.txt", documents, root, location)
      dirty.edit(in: NSRange(location: 0, length: 0), with: "mine ")

      try FileManager.default.removeItem(at: root.appendingPathComponent("lib/clean.txt"))
      try FileManager.default.removeItem(at: root.appendingPathComponent("lib/dirty.txt"))
      let deleted = await waitUntil { clean.disk == .deleted && dirty.disk == .deleted }
      XCTAssertTrue(deleted, "\(route): \(clean.disk) \(dirty.disk)")
      XCTAssertFalse(clean.isDirty, "\(route): a clean buffer stays clean")
      XCTAssertEqual(clean.text as String, "c\n", "its text stays")
      XCTAssertTrue(dirty.isDirty)

      await saved(clean)
      XCTAssertEqual(try disk("lib/clean.txt", in: root), "c\n", "\(route): ⌘S creates it again")
      XCTAssertEqual(clean.disk, .inStep)
      await saved(dirty)
      XCTAssertEqual(try disk("lib/dirty.txt", in: root), "mine d\n")
      XCTAssertFalse(dirty.isDirty)

      // Its folder gone too: a save doesn't bring the folder back.
      try FileManager.default.removeItem(at: root.appendingPathComponent("lib"))
      _ = await waitUntil { dirty.disk == .deleted }
      dirty.edit(in: NSRange(location: 0, length: 0), with: "more ")
      await saved(dirty)
      XCTAssertEqual(
        dirty.saveFailure, .failed("its folder no longer exists"), "\(route)")
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("lib").path))
    }
  }

  func testADeletedFileThatComesBackAsItWasIsInStepAgain() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    try FileManager.default.removeItem(at: root.appendingPathComponent("a.txt"))
    _ = await waitUntil { document.disk == .deleted }
    try write("one\n", to: "a.txt", in: root)
    let back = await waitUntil { document.disk == .inStep }
    XCTAssertTrue(back, "\(document.disk)")
    XCTAssertTrue(document.isDirty, "the buffer's edits stay")
  }

  func testAFileThatBecomesReadOnlyLocksItsTab() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let url = root.appendingPathComponent("a.txt")
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    // A permission change alone may not reach the watch; a touch does.
    try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    let locked = await waitUntil { document.access != .writable }
    XCTAssertTrue(locked)
    XCTAssertFalse(document.isEditable)
  }
}
