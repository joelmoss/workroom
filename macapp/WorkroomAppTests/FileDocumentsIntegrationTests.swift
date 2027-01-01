import DaemonConnection
import Defaults
import EditorRules
import TextEngine
import UniformTypeIdentifiers
import WorkroomVCS
import XCTest
import os

@testable import Workroom

/// A file tab's buffer end to end (#896), on `FileDocumentsTestCase`'s scaffold: saving, editing
/// tools, hosts, read-only files, closing and the shared buffer. Auto save, changes on disk and
/// backups have classes of their own.
@MainActor
final class FileDocumentsIntegrationTests: FileDocumentsTestCase {
  // MARK: Saving

  func testDirtyStateAcrossDistantEditsAndLengthChanges() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a😀bcd".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    func edit(_ start: Int, _ length: Int, _ string: String) {
      document.edit(in: NSRange(location: start, length: length), with: string)
    }
    edit(5, 1, "D")
    edit(1, 2, "")
    edit(0, 0, "😀")
    XCTAssertTrue(document.isDirty)
    edit(0, 3, "a😀")
    XCTAssertTrue(document.isDirty, "the last character still differs")
    edit(5, 1, "d")
    XCTAssertFalse(document.isDirty)
    edit(1, 2, "😁")
    await saved(document)
    edit(0, 1, "A")
    edit(0, 1, "a")
    XCTAssertFalse(document.isDirty, "edits now compare with the new saved text")
    edit(1, 2, "😀")
    XCTAssertTrue(document.isDirty)
  }

  func testDistantReplacementsStillCompareEveryRangeAfterOffsetsShift() async throws {
    let original = "a" + String(repeating: "x", count: 8192) + "😀"
    let (documents, root, location) = try await documents(
      ["a.txt": Data(original.utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(8193..<8195), with: "😁")
    document.edit(in: NSRange(0..<1), with: "A")
    document.edit(in: NSRange(8193..<8195), with: "😀")
    XCTAssertTrue(document.isDirty, "the earlier replacement remains")
    document.edit(in: NSRange(4096..<4096), with: "z")
    document.edit(in: NSRange(0..<1), with: "a")
    document.edit(in: NSRange(4097..<4098), with: "")
    XCTAssertTrue(document.isDirty, "lengths match but the inserted z remains")
    document.edit(in: NSRange(4096..<4097), with: "x")
    XCTAssertFalse(document.isDirty)
  }

  /// Include the daemon round trip, but distinguish time waiting for it from time the editor
  /// can't respond. Each sample changes one character near EOF in a file with save rules.
  func testLargeFileSaveAndReloadBenchmark() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1")
    let line = "let text = \"こんにちは κόσμε 👋\"\n"
    let body = String(repeating: line, count: 4_000_000 / line.utf8.count)
    let original = Data((body + "a\n").utf8)
    let (documents, root, location) = try await documents(
      [
        "bench.txt": original,
        ".editorconfig": Data("root = true\n[*]\ntrim_trailing_whitespace = true\n".utf8),
      ], route: .local)
    let document = await open("bench.txt", documents, root, location)
    let url = root.appendingPathComponent("bench.txt")
    let end = NSRange(location: document.length - 2, length: 1)
    var timings: [String: [Double]] = [:]
    func time(_ name: String, _ operation: @MainActor () async -> Void) async {
      var previous = DispatchTime.now().uptimeNanoseconds
      let start = previous
      var longest: UInt64 = 0
      func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        longest = max(longest, now - previous)
        previous = now
      }
      let ticker = Task { @MainActor in
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(1))
          tick()
        }
      }
      await operation()
      tick()
      ticker.cancel()
      timings[name + " total", default: []].append(Double(previous - start) / 1e6)
      timings[name + " longest main actor gap", default: []].append(Double(longest) / 1e6)
      await ticker.value
    }
    for _ in 0..<7 {
      document.edit(in: end, with: "b  ")
      await time("save") { await self.saved(document) }
      XCTAssertFalse(document.isDirty)
      XCTAssertEqual(document.text.substring(from: end.location), "b\n")
      try original.write(to: url)
      await time("reload") { await document.checkDisk() }
      XCTAssertEqual(document.text.substring(from: end.location), "a\n")
    }
    // Invalidate the banner's comparison by typing again before choosing Reload.
    for i in 0..<7 {
      let tail = i.isMultiple(of: 2) ? "c\n" : "a\n"
      document.edit(in: end, with: "m")
      try Data((body + tail).utf8).write(to: url)
      await document.checkDisk()
      XCTAssertNotNil(document.diskText)
      document.edit(in: end, with: "M")
      await time("banner reload after typing") { await document.reloadFromDisk()?.value }
      XCTAssertEqual(document.text.substring(from: end.location), tail)
      XCTAssertFalse(document.isDirty)
    }
    for (key, samples) in timings.sorted(by: { $0.key < $1.key }) {
      print("file tab \(key), \(original.count) bytes: median \(samples.sorted()[3]) ms")
    }
  }

  /// End-to-end, including the daemon and any debounce before parsing. A visible editor
  /// takes save-rule edits individually; a disk change is one mirrored replacement.
  func testMarkdownSaveAndReloadParseBenchmark() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1")
    let section =
      "## Heading\n\n" + String(repeating: "Plain words in a paragraph. ", count: 32)
      + "End.\n\n```swift\nlet width = 1\n```\n\n"
    let body = String(repeating: section, count: 1_000_000 / section.utf8.count)
    let original = Data((body + "a\n").utf8)
    let (documents, root, location) = try await documents(
      [
        "bench.md": original,
        ".editorconfig": Data("root = true\n[*]\ntrim_trailing_whitespace = true\n".utf8),
      ], route: .local)
    let document = await open("bench.md", documents, root, location)
    let view = View(document)
    defer { withExtendedLifetime(view) {} }
    let url = root.appendingPathComponent("bench.md")
    let end = NSRange(location: document.length - 2, length: 1)
    try await document.waitForParse("initial Markdown")
    var timings: [String: [Double]] = [:]
    func measure(_ name: String, _ operation: () async -> Void) async throws {
      let start = DispatchTime.now().uptimeNanoseconds
      await operation()
      try await document.waitForParse(name)
      let elapsed = DispatchTime.now().uptimeNanoseconds - start
      timings[name, default: []].append(Double(elapsed) / 1e6)
      XCTAssertFalse(document.isDirty)
    }
    for _ in 0..<7 {
      document.edit(in: end, with: "b ")
      try await measure("formatted save") { await self.saved(document) }
      XCTAssertEqual(document.text.substring(from: end.location), "b\n")
      try original.write(to: url)
      try await measure("external reload") { await document.checkDisk() }
      XCTAssertEqual(document.text.substring(from: end.location), "a\n")
    }
    for (key, samples) in timings.sorted(by: { $0.key < $1.key }) {
      let median = samples.sorted()[3]
      print("file tab \(key) through parse, \(original.count) bytes: median \(median) ms")
    }
  }

  func testFormattingAndReloadKeepTheParseSeedButDropUntrackedBracketOffsets() async throws {
    let (documents, root, location) = try await documents(
      [
        "a.swift": Data("let n = 1 // comment\n".utf8),
        ".editorconfig": Data("root = true\n[*]\ntrim_trailing_whitespace = true\n".utf8),
      ], route: .local)
    let document = await open("a.swift", documents, root, location)
    let view = View(document)
    document.edit(in: NSRange(location: document.length - 1, length: 0), with: " ")
    try await document.waitForParse("text before trimming")
    var previous = try XCTUnwrap(document.syntax)
    var invalidations = 0
    // At invalidation, before the new parse can finish even on a busy test runner.
    view.onSyntaxChange = { doc in
      guard doc.syntax == nil else { return }
      invalidations += 1
      XCTAssertTrue(doc.parseSeed === previous)
      XCTAssertNil(doc.stringsAndComments(in: NSRange(location: 0, length: doc.length)))
    }
    await saved(document)
    XCTAssertEqual(invalidations, 1)
    try await document.waitForParse("trimmed text")
    previous = try XCTUnwrap(document.syntax)
    try write("let n = 2 // comment\n", to: "a.swift", in: root)
    await document.checkDisk()
    XCTAssertEqual(invalidations, 2)
    try await document.waitForParse("reloaded text")
    XCTAssertEqual(view.textView.string, "let n = 2 // comment\n")
    XCTAssertEqual(
      document.stringsAndComments(in: NSRange(location: 0, length: document.length)),
      [NSRange(location: 10, length: 10)])
  }

  /// Hold the daemon write until the test has edited the buffer and requested any follow-up.
  private func duringFirstWrite(
    _ document: FileDocument, gate: AsyncStream<Void>.Continuation, edit: () -> Void
  ) async throws -> Task<Void, Never> {
    defer { gate.finish() }
    let first = try XCTUnwrap(document.save())
    let started = await waitUntil { document.writesStarted == 1 }
    XCTAssertTrue(started, "timed out waiting for the first write to start")
    XCTAssertTrue(document.isSaving)
    edit()
    return first
  }

  func testImageFilesOpenReadOnlyThroughBothFileServices() async throws {
    // A 3 × 2 WebP. ImageIO reads WebP but doesn't encode it.
    let webp = try XCTUnwrap(
      Data(
        base64Encoded:
          "UklGRjwAAABXRUJQVlA4IDAAAADQAQCdASoDAAIAAgA0JaACdLoB+AADsAD+8MQL/yC5YXXI1/8gP+QH/ID/+PIAAAA="
      ))
    let files = [
      "shot.webp": webp,
      "shot.png": FileDocumentImageTests.png(width: 3, height: 2),
      "shot.jpg": FileDocumentImageTests.encode(.jpeg, width: 3, height: 2),
    ]
    for route in [Route.local, .host] {
      let (documents, root, location) = try await documents(files, route: route)
      for path in files.keys {
        let document = await open(path, documents, root, location)
        XCTAssertEqual(document.image?.width, 3, "\(route) \(path)")
        XCTAssertEqual(document.image?.height, 2, "\(route) \(path)")
        XCTAssertFalse(document.isEditable)
      }
    }
  }

  func testAnImageCanSkipUnchangedBytesOnlyWhileItStillHasPixels() async throws {
    let bytes = FileDocumentImageTests.png(width: 3, height: 2)
    let (documents, root, location) = try await documents(["shot.png": bytes], route: .host)
    let url = root.appendingPathComponent("shot.png")
    let document = await open("shot.png", documents, root, location)
    let original = try XCTUnwrap(document.image)
    XCTAssertEqual(document.knownDiskHash, FileContents.sha256(of: bytes))
    await document.read()
    XCTAssertTrue(document.image === original)

    try FileManager.default.removeItem(at: url)
    await document.checkDisk()
    XCTAssertNil(document.image)
    XCTAssertNil(document.knownDiskHash)
    guard case .failed = document.status else { return XCTFail("missing image not reported") }
    XCTAssertFalse(document.hasSomethingToSave)
    XCTAssertNil(document.save())
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

    try bytes.write(to: url)
    await document.read()
    XCTAssertEqual(document.image?.width, 3)
    XCTAssertFalse(document.isEditable)
    try FileDocumentImageTests.png(width: 7, height: 2).write(to: url)
    await document.checkDisk()
    XCTAssertEqual(document.image?.width, 7)
  }

  func testASaveWritesTheBufferAndKeepsLineEndingsFinalNewlineAndMode() async throws {
    for route in [Route.local, .host] {
      let crlf = Data("one\r\ntwo".utf8)
      let (documents, root, location) = try await documents(
        ["crlf.txt": crlf, "bin/run.sh": Data("#!/bin/sh\necho hi\n".utf8)], route: route)
      let script = root.appendingPathComponent("bin/run.sh")
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

      let document = await open("crlf.txt", documents, root, location)
      XCTAssertEqual(document.status, .ready, "\(route)")
      XCTAssertTrue(document.isEditable, "\(route)")
      document.edit(in: NSRange(location: 3, length: 0), with: "!")
      XCTAssertTrue(document.isDirty)
      XCTAssertTrue(documents.isDirty(document.key))
      await saved(document)
      XCTAssertNil(document.saveFailure, "\(route)")
      XCTAssertFalse(document.isDirty, "\(route)")
      XCTAssertFalse(documents.isDirty(document.key))
      XCTAssertEqual(
        try Data(contentsOf: root.appendingPathComponent("crlf.txt")), Data("one!\r\ntwo".utf8),
        "\(route): CRLF and no final newline kept")

      let run = await open("bin/run.sh", documents, root, location)
      run.edit(in: NSRange(location: run.length, length: 0), with: "echo bye\n")
      await saved(run)
      XCTAssertNil(run.saveFailure)
      let mode = try FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions]
      XCTAssertEqual(mode as? Int, 0o755, "\(route): permission bits kept")
      XCTAssertEqual(
        try String(contentsOf: script, encoding: .utf8), "#!/bin/sh\necho hi\necho bye\n")
    }
  }

  func testAByteOrderMarkIsKept() async throws {
    let bom = Data([0xEF, 0xBB, 0xBF]) + Data("a\nb".utf8)
    let (documents, root, location) = try await documents(["bom.txt": bom], route: .local)
    let document = await open("bom.txt", documents, root, location)
    XCTAssertEqual(document.text as String, "a\nb")
    document.edit(in: NSRange(location: 0, length: 1), with: "A")
    await saved(document)
    XCTAssertEqual(
      try Data(contentsOf: root.appendingPathComponent("bom.txt")),
      Data([0xEF, 0xBB, 0xBF]) + Data("A\nb".utf8))
  }

  func testAFileChangedOnDiskIsAConflictUntilOverwritten() async throws {
    for route in [Route.local, .host] {
      let (documents, root, location) = try await documents(
        ["a.txt": Data("one\n".utf8)], route: route)
      let document = await open("a.txt", documents, root, location)
      try Data("theirs\n".utf8).write(to: root.appendingPathComponent("a.txt"))
      document.edit(in: NSRange(location: 0, length: 3), with: "mine")
      await saved(document)
      let disk = try XCTUnwrap(document.conflict, "\(route)")
      XCTAssertEqual(disk, FileContents.sha256(of: Data("theirs\n".utf8)))
      XCTAssertTrue(document.isDirty)
      XCTAssertEqual(
        try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "theirs\n")

      await saved(document, overwriting: disk)
      XCTAssertNil(document.conflict)
      XCTAssertFalse(document.isDirty, "\(route)")
      XCTAssertEqual(
        try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "mine\n")
    }
  }

  func testAnEditDuringASaveKeepsTheBufferDirty() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "1")
    let save = document.save()
    XCTAssertTrue(document.isSaving)
    // Edit before the save can even start its .editorconfig read.
    document.edit(in: NSRange(location: 0, length: 0), with: "2")
    await save?.value
    XCTAssertTrue(document.isDirty, "typed after the save's snapshot")
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "1one\n")
    await saved(document)
    XCTAssertFalse(document.isDirty)
  }

  func testRepeatedSaveWritesNewEditsOnceAndWaitsForBothWrites() async throws {
    let gate = AsyncStream<Void>.makeStream()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, writeGate: gate.stream)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "1")
    let first = try await duringFirstWrite(document, gate: gate.continuation) {
      document.edit(in: NSRange(location: 0, length: 0), with: "2")
      document.save()
      document.save()
    }
    await first.value
    XCTAssertEqual(document.writesStarted, 2)
    XCTAssertFalse(document.isSaving)
    XCTAssertFalse(document.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "21one\n")
  }

  func testSaveBeforeTheHostReadsEditorConfigReplacesThePendingRequest() async throws {
    let (documents, root, location) = try await documents(["a.txt": Data()], route: .host)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "A")
    let first = document.save()
    document.edit(in: NSRange(location: 1, length: 0), with: "B")
    document.save()
    document.edit(in: NSRange(location: 2, length: 0), with: "C")
    await first?.value
    XCTAssertEqual(document.writesStarted, 1)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a.txt")), Data("AB".utf8))
    XCTAssertTrue(document.isDirty)
    XCTAssertEqual(document.snapshot, "ABC")
  }

  func testRemoteSaveOfAlreadyFormattedTextRefreshesRulesAndKeepsLaterTypingDirty() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("\u{feff}one\r\n".utf8), ".editorconfig": Data("root=true\n".utf8)],
      route: .host)
    let document = await open("a.txt", documents, root, location)
    await document.readEditorConfig()
    let config =
      "root=true\n[*]\nindent_size=7\ntrim_trailing_whitespace=true\ninsert_final_newline=true"
    try Data(config.utf8).write(to: root.appendingPathComponent(".editorconfig"))
    document.edit(in: NSRange(location: 0, length: 0), with: "A")
    let first = try XCTUnwrap(document.save())
    document.edit(in: NSRange(location: 1, length: 0), with: "B")
    document.save()
    document.edit(in: NSRange(location: 2, length: 0), with: "C")
    await first.value
    XCTAssertNil(document.saveFailure)
    XCTAssertEqual(document.editorConfig.indentSize, .columns(7))
    XCTAssertEqual(
      try Data(contentsOf: root.appendingPathComponent("a.txt")), Data("\u{feff}ABone\r\n".utf8))
    XCTAssertEqual(document.snapshot, "ABCone\r\n")
    XCTAssertTrue(document.isDirty)
  }

  func testLargeRemoteEditsPreserveBytesAndDetectExternalChanges() async throws {
    let text = String(repeating: "line 👋\r\n", count: 20_000)
    let original = Data(("\u{feff}" + text).utf8)
    let (documents, root, location) = try await documents(["a.txt": original], route: .host)
    let url = root.appendingPathComponent("a.txt")
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 4), with: "first")
    document.edit(in: NSRange(location: document.length, length: 0), with: "last\r\n")
    await saved(document)
    XCTAssertFalse(document.isDirty)
    let expected = Data("\u{feff}first".utf8) + original.dropFirst(7) + Data("last\r\n".utf8)
    XCTAssertEqual(try Data(contentsOf: url), expected)
    document.edit(in: NSRange(location: 0, length: 5), with: "other")
    try original.write(to: url)
    await saved(document)
    XCTAssertEqual(document.conflict, FileContents.sha256(of: original))
    XCTAssertTrue(document.isDirty)
    XCTAssertEqual(try Data(contentsOf: url), original)
    await saved(document, overwriting: document.conflict)
    XCTAssertFalse(document.isDirty)
    XCTAssertEqual(try Data(contentsOf: url), Data(("\u{feff}" + document.snapshot).utf8))
  }

  func testQueuedSaveFormatsOnlyTheLastRequestedTextAndLeavesLaterTypingDirty() async throws {
    let gate = AsyncStream<Void>.makeStream()
    let config = "root = true\n[*]\ntrim_trailing_whitespace = true\ninsert_final_newline = true"
    let (documents, root, location) = try await documents(
      [".editorconfig": Data(config.utf8), "a.txt": Data()], route: .local, writeGate: gate.stream)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "A\n")
    let first = try await duringFirstWrite(document, gate: gate.continuation) {
      document.edit(in: NSRange(location: 2, length: 0), with: "B")
      document.save()
      document.edit(in: NSRange(location: 3, length: 0), with: "2  ")
      document.save()
      document.edit(in: NSRange(location: 6, length: 0), with: "C")
    }
    await first.value
    XCTAssertEqual(document.writesStarted, 2)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a.txt")), Data("A\nB2\n".utf8))
    XCTAssertEqual(document.snapshot, "A\nB2  C")
    XCTAssertTrue(documents.isDirty(document.key))
    await saved(document)
    XCTAssertFalse(document.isDirty)
    XCTAssertEqual(document.snapshot, "A\nB2  C\n")
  }

  func testRepeatedSaveStopsAtAConflict() async throws {
    let gate = AsyncStream<Void>.makeStream()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, writeGate: gate.stream)
    let document = await open("a.txt", documents, root, location)
    let url = root.appendingPathComponent("a.txt")
    try Data("theirs".utf8).write(to: url)
    document.edit(in: NSRange(location: 0, length: 0), with: "1")
    _ = try await duringFirstWrite(document, gate: gate.continuation) {
      document.edit(in: NSRange(location: 0, length: 0), with: "2")
      document.save()
    }
    await document.saveSettled()
    XCTAssertEqual(document.writesStarted, 1)
    XCTAssertNotNil(document.conflict)
    XCTAssertTrue(document.isDirty)
    XCTAssertEqual(try Data(contentsOf: url), Data("theirs".utf8))
  }

  func testSavingAnUndoBackToTheOriginalTextKeepsCloseWaiting() async throws {
    let gate = AsyncStream<Void>.makeStream()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, writeGate: gate.stream)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "1")
    _ = try await duringFirstWrite(document, gate: gate.continuation) {
      document.edit(in: NSRange(location: 0, length: 1), with: "")
      XCTAssertTrue(documents.isDirty(document.key))
      XCTAssertTrue(document.hasSomethingToSave)
      document.save()
    }
    let closes = await FileCloseGuard.resolve([.init(document: document)], documents: documents) {
      _ in
      XCTFail("the close should wait for the undo to land")
      return .cancel
    }
    XCTAssertTrue(closes)
    XCTAssertEqual(document.writesStarted, 2)
    XCTAssertFalse(document.isDirty)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a.txt")), Data("one\n".utf8))
  }

  func testASlowFailedSaveShowsActivityAndDoesNotReplayTheQueuedSave() async throws {
    let root = try gitRepo()
    let gate = AsyncStream<Void>.makeStream()
    let router = RepositoryRouter(localFileWriter: { _ in
      for await _ in gate.stream {}
      throw FileSaveFailure.hostOffline
    })
    let documents = FileDocuments(router: router)
    let document = documents.document(for: key("a.txt", root, nil))
    document.apply(FileContents(data: Data(), access: .writable))
    document.edit(in: NSRange(location: 0, length: 0), with: "one")
    document.save()
    XCTAssertFalse(document.showsSaving, "a quick save shouldn't flash the indicator")
    let pending = await waitUntil { document.showsSaving && document.writesStarted == 1 }
    XCTAssertTrue(pending, "timed out waiting for the slow-save indicator during the first write")
    document.edit(in: NSRange(location: 3, length: 0), with: "!")
    document.save()
    gate.continuation.finish()
    await document.saveSettled()
    XCTAssertFalse(document.showsSaving)
    XCTAssertEqual(document.writesStarted, 1)
    XCTAssertEqual(document.saveFailure, .hostOffline)
    XCTAssertTrue(document.isDirty)
    XCTAssertEqual(document.snapshot, "one!")
  }

  // MARK: Editing tools (#900)

  /// The workroom's `.editorconfig` is read through the host's file service, when the buffer
  /// opens and on save, and the save makes its rules' edits in the buffer before writing it.
  func testASaveTrimsAndEndsTheFileAsTheEditorConfigSays() async throws {
    // More folders than a single batch: the root rules still reach both open and save.
    let path = String(repeating: "sub/", count: 17) + "a.txt"
    for route in [Route.local, .host] {
      let config = """
        root = true
        [*.txt]
        indent_style = tab
        """
      let (documents, root, location) = try await documents(
        [".editorconfig": Data(config.utf8), path: Data("one  \n  two  \nthree".utf8)],
        route: route)
      let document = await open(path, documents, root, location)
      await document.readEditorConfig()
      XCTAssertEqual(document.editorConfig.indentStyle, .tab, "\(route): read when it opens")
      XCTAssertEqual(
        document.detectedIndent, nil, "\(route): two indented lines are too few to tell")

      try Data((config + "\ntrim_trailing_whitespace = true\ninsert_final_newline = true\n").utf8)
        .write(to: root.appendingPathComponent(".editorconfig"))
      document.edit(in: NSRange(location: 0, length: 0), with: "1")
      await saved(document)
      XCTAssertNil(document.saveFailure, "\(route)")
      let expected = "1one\n  two\nthree\n"
      XCTAssertEqual(
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8),
        expected, "\(route): read again on save")
      XCTAssertEqual(
        document.text as String, expected, "\(route): the buffer shows what was written")
      XCTAssertFalse(document.isDirty, "\(route)")
    }
  }

  /// A buffer whose first read failed (a tab restored while its host was offline) reads its
  /// `.editorconfig` once the file reads, not only at its next save.
  func testTheEditorConfigIsReadOnceAFailedFileReads() async throws {
    let root = try gitRepo()
    try Data("root = true\n[*]\nindent_style = tab\n".utf8)
      .write(to: root.appendingPathComponent(".editorconfig"))
    try Data("one\n".utf8).write(to: root.appendingPathComponent("a.txt"))
    _ = try await startDaemon()
    let hostID = UUID()
    let manager = HostConnectionManager()
    let remote = try await DaemonClient.connect(
      host: .remote(hostID), socketPath: daemons.last!.socketPath)
    connections.append(remote)
    _ = try await manager.connect(host: .remote(hostID)) { remote }
    // The host can't be reached until the test says so.
    let offline = OSAllocatedUnfairLock(initialState: true)
    let router = RepositoryRouter(
      connections: manager,
      connectRemote: { _ in
        if offline.withLock({ $0 }) { throw FileSaveFailure.hostOffline }
      })
    let location = try RepositoryLocation.remote(host: hostID, path: root.path)
    try router.register(.init(location: location, sharedLocation: location))
    let documents = FileDocuments(router: router)
    let document = await open("a.txt", documents, root, location)
    XCTAssertEqual(document.status, .failed("File unavailable"))

    offline.withLock { $0 = false }
    await document.checkDisk()
    XCTAssertEqual(document.status, .ready)
    let read = await waitUntil { await document.editorConfig.indentStyle == .tab }
    XCTAssertTrue(read, "read with the file, not left for a save")
  }

  /// With no `.editorconfig`, Settings ▸ Editor's On Save settings apply; off, nothing changes.
  func testASaveFollowsTheOnSaveSettingsWithoutAnEditorConfig() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one  ".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "1")
    await saved(document)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "1one  ",
      "off by default")

    Defaults[.editorTrimTrailingWhitespace] = true
    Defaults[.editorInsertFinalNewline] = true
    defer { Defaults.reset(.editorTrimTrailingWhitespace, .editorInsertFinalNewline) }
    document.edit(in: NSRange(location: 0, length: 0), with: "2")
    await saved(document)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "21one\n")
  }

  /// A file's indentation is looked for once, when it opens.
  func testIndentationIsDetectedWhenTheFileOpens() async throws {
    let text = (0..<6).map { "\tline \($0)" }.joined(separator: "\n")
    let (documents, root, location) = try await documents(
      ["main.c": Data(text.utf8)], route: .local)
    let document = await open("main.c", documents, root, location)
    XCTAssertEqual(document.detectedIndent, DetectedIndent(usesTabs: true, width: nil))
  }

  // MARK: Hosts

  func testSavingToAnOfflineHostFailsAtOnceAndKeepsTheChanges() async throws {
    let root = try gitRepo()
    try Data("one\n".utf8).write(to: root.appendingPathComponent("a.txt"))
    _ = try await startDaemon()
    let hostID = UUID()
    let manager = HostConnectionManager()
    let remote = try await DaemonClient.connect(
      host: .remote(hostID), socketPath: daemons.last!.socketPath)
    _ = try await manager.connect(host: .remote(hostID)) { remote }
    // As the app's: a read of an offline host's files waits for it to connect again.
    let router = RepositoryRouter(
      connections: manager,
      connectRemote: { host in
        if await manager.snapshot(for: host).status != .connected {
          try await Task.sleep(for: .seconds(60))
        }
      })
    let location = try RepositoryLocation.remote(host: hostID, path: root.path)
    try router.register(.init(location: location, sharedLocation: location))
    let documents = FileDocuments(router: router)
    let document = await open("a.txt", documents, root, location)
    XCTAssertTrue(document.isEditable)

    await remote.close()
    let offline = await waitUntil {
      await manager.snapshot(for: .remote(hostID)).status != .connected
    }
    XCTAssertTrue(offline)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    let started = ContinuousClock.now
    await saved(document)
    XCTAssertLessThan(
      ContinuousClock.now - started, .seconds(10), "its .editorconfig waits for no reconnect")
    XCTAssertEqual(document.saveFailure, .hostOffline)
    XCTAssertEqual(document.saveFailure?.message, "Couldn't save: host is offline")
    XCTAssertTrue(document.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "one\n")
  }

  // MARK: Read-only

  func testReadOnlyFilesSayWhy() async throws {
    let latin1 = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])  // "café" in Latin 1
    let (documents, root, location) = try await documents(
      [
        "locked.txt": Data("x\n".utf8), "latin1.txt": latin1, ".env": Data("SECRET=1\n".utf8),
      ], route: .local)
    try Data(".env\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
    let locked = root.appendingPathComponent("locked.txt")
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: locked.path)

    let lockedDocument = await open("locked.txt", documents, root, location)
    XCTAssertEqual(lockedDocument.access, .readOnly(.filePermission))
    XCTAssertFalse(lockedDocument.isEditable)

    let config = await open(".git/config", documents, root, location)
    XCTAssertEqual(config.access, .readOnly(.gitDirectory))

    let notUTF8 = await open("latin1.txt", documents, root, location)
    await notUTF8.checkDisk()
    XCTAssertEqual(notUTF8.status, .ready)
    XCTAssertEqual(notUTF8.access, .readOnly(.notUTF8))
    XCTAssertEqual(notUTF8.text as String, "café\n")

    let env = await open(".env", documents, root, location)
    XCTAssertEqual(env.access, .writable, "an ignored file is editable")
  }

  // MARK: Closing

  func testOneFileIsAskedSaveDontSaveOrCancel() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8), "b.txt": Data("b\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    b.edit(in: NSRange(location: 0, length: 0), with: "2")

    var asked: [FileCloseGuard.Question] = []
    let cancelled = await FileCloseGuard.resolve([.init(document: a)], documents: documents) {
      asked.append($0)
      return .cancel
    }
    XCTAssertFalse(cancelled)
    XCTAssertEqual(asked, [.unsaved(name: "a.txt", purpose: .close)], "one file: the alert")
    XCTAssertTrue(a.isDirty)

    let saved = await FileCloseGuard.resolve([.init(document: a)], documents: documents) { _ in
      .save
    }
    XCTAssertTrue(saved)
    XCTAssertFalse(a.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "1a\n")

    let dropped = await FileCloseGuard.resolve([.init(document: b)], documents: documents) { _ in
      .dontSave
    }
    XCTAssertTrue(dropped)
    XCTAssertNil(documents.existing(b.key), "Don't Save forgets the changes")
    XCTAssertFalse(documents.isDirty(b.key))
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "b\n")
  }

  /// Two or more files: one sheet listing them all. Cancel keeps every change; Save All saves
  /// each; Discard forgets each.
  func testTwoFilesGetTheSheetWithSaveAllDiscardAndCancel() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8), "b.txt": Data("b\n".utf8), "c.txt": Data("c\n".utf8)],
      route: .local)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    for document in [a, b] { document.edit(in: NSRange(location: 0, length: 0), with: "1") }

    var asked: [FileCloseGuard.Question] = []
    let entries = [a, b].map { FileCloseGuard.Entry(document: $0) }
    let cancelled = await FileCloseGuard.resolve(entries, documents: documents) {
      asked.append($0)
      return .cancel
    }
    XCTAssertFalse(cancelled)
    XCTAssertEqual(
      asked,
      [.sheet(purpose: .close, rows: [.init(key: a.key), .init(key: b.key)], grouped: false)],
      "one sheet for both, never an alert per file")
    XCTAssertTrue(a.isDirty && b.isDirty, "Cancel keeps every change")

    let saved = await FileCloseGuard.resolve(entries, documents: documents) { _ in .save }
    XCTAssertTrue(saved)
    XCTAssertFalse(a.isDirty || b.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "1b\n")

    let c = await open("c.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "2")
    c.edit(in: NSRange(location: 0, length: 0), with: "2")
    let discarded = await FileCloseGuard.resolve(
      [a, c].map { FileCloseGuard.Entry(document: $0) }, documents: documents
    ) { _ in .dontSave }
    XCTAssertTrue(discarded)
    XCTAssertTrue(documents.dirtyKeys.isEmpty, "Discard forgets both")
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("c.txt"), encoding: .utf8), "c\n")
  }

  /// Save All where one file changed on disk and the person cancels its Overwrite: nothing closes,
  /// the file that saved stays saved, and the sheet comes back with only the other, saying why.
  func testSaveAllThatPartlyFailsAsksAgainAboutOnlyTheFilesStillDirty() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8), "b.txt": Data("b\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    for document in [a, b] { document.edit(in: NSRange(location: 0, length: 0), with: "1") }
    try Data("theirs\n".utf8).write(to: root.appendingPathComponent("b.txt"))

    var asked: [FileCloseGuard.Question] = []
    let closes = await FileCloseGuard.resolve(
      [a, b].map { FileCloseGuard.Entry(document: $0) }, documents: documents
    ) { question in
      asked.append(question)
      return asked.count == 1 ? .save : .cancel
    }
    XCTAssertFalse(closes, "a file left unsaved closes nothing")
    XCTAssertEqual(
      asked,
      [
        .sheet(purpose: .close, rows: [.init(key: a.key), .init(key: b.key)], grouped: false),
        .changedOnDisk(name: "b.txt"),
        .sheet(
          purpose: .close, rows: [.init(key: b.key, reason: "Not saved: it changed on disk")],
          grouped: false),
      ])
    XCTAssertFalse(a.isDirty, "the file that saved stays saved")
    XCTAssertTrue(b.isDirty)
    XCTAssertFalse(b.isClosing)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "theirs\n")
  }

  /// A delete that keeps some files on disk (a project's root checkout when only its workrooms
  /// go): Save All saves those, and the rest are handed back to discard with the delete.
  func testADeleteSavesOnlyTheFilesItKeeps() async throws {
    let (documents, root, location) = try await documents(
      ["kept.txt": Data("k\n".utf8), "gone.txt": Data("g\n".utf8)], route: .local)
    let kept = await open("kept.txt", documents, root, location)
    let gone = await open("gone.txt", documents, root, location)
    for document in [kept, gone] { document.edit(in: NSRange(location: 0, length: 0), with: "1") }

    var asked: [FileCloseGuard.Question] = []
    let discarding = await FileCloseGuard.decide(
      [.init(document: kept, survives: true), .init(document: gone)],
      for: .delete(project: true), grouped: true
    ) {
      asked.append($0)
      return .save
    }
    XCTAssertEqual(discarding, [gone.key], "the deleted file's changes go with the delete")
    XCTAssertEqual(asked.count, 1, "one sheet")
    XCTAssertFalse(kept.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("kept.txt"), encoding: .utf8), "1k\n")
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("gone.txt"), encoding: .utf8), "g\n",
      "Save All doesn't save a file the delete takes")

    // Only kept files: the delete asks as a close does, with Save.
    kept.edit(in: NSRange(location: 0, length: 0), with: "2")
    asked = []
    _ = await FileCloseGuard.decide(
      [.init(document: kept, survives: true)], for: .delete(project: true)
    ) {
      asked.append($0)
      return .cancel
    }
    XCTAssertEqual(asked, [.unsaved(name: "kept.txt", purpose: .close)])
  }

  /// The commit sheet's warning lists every dirty buffer of its working copy and no other, and
  /// its Save All empties it.
  func testTheCommitWarningListsTheWorkroomsDirtyBuffers() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8), "b.txt": Data("b\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    let elsewhere = documents.document(
      for: .init(directory: "/other", path: "a.txt", location: nil))
    elsewhere.apply(FileContents(data: Data("x\n".utf8), access: .writable))
    for document in [b, a, elsewhere] {
      document.edit(in: NSRange(location: 0, length: 0), with: "1")
    }

    let listed = documents.dirty(in: root.path, location: nil)
    XCTAssertEqual(listed.map(\.key.path), ["a.txt", "b.txt"], "its own files, by path")
    let reasons = await FileCloseGuard.saveAll(listed) { _ in .cancel }
    XCTAssertTrue(reasons.isEmpty)
    XCTAssertTrue(documents.dirty(in: root.path, location: nil).isEmpty)
    XCTAssertTrue(elsewhere.isDirty, "another workroom's buffer is left alone")
  }

  func testASaveThatFailsKeepsTheTabOpen() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    try Data("theirs\n".utf8).write(to: root.appendingPathComponent("a.txt"))
    var asked: [FileCloseGuard.Question] = []
    let closes = await FileCloseGuard.resolve([.init(document: a)], documents: documents) {
      question in
      asked.append(question)
      return asked.count == 1 ? .save : .cancel
    }
    XCTAssertFalse(closes, "a conflict cancelled leaves the tab open")
    XCTAssertEqual(
      asked, [.unsaved(name: "a.txt", purpose: .close), .changedOnDisk(name: "a.txt")],
      "the close asks about the conflict itself")
    XCTAssertTrue(a.isDirty)
    XCTAssertFalse(a.isClosing)

    // Overwrite, from the close's own question, saves and lets the close go ahead.
    let overwritten = await FileCloseGuard.resolve([.init(document: a)], documents: documents) {
      _ in .save
    }
    XCTAssertTrue(overwritten)
    XCTAssertFalse(a.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "1a\n")
  }

  /// ⌘S, then a close before the save lands: the close waits for it, and asks nothing.
  func testACloseWaitsForASaveUnderWay() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    a.save()
    var asked = 0
    let closes = await FileCloseGuard.resolve([.init(document: a)], documents: documents) { _ in
      asked += 1
      return .cancel
    }
    XCTAssertTrue(closes)
    XCTAssertEqual(asked, 0)
  }

  /// A link in the workroom to a file outside it opens its target, read-only, here and on a host.
  func testALinkOutOfTheWorkroomOpensReadOnly() async throws {
    for route in [Route.local, .host] {
      let outside = try gitRepo()
      try Data("shared\n".utf8).write(to: outside.appendingPathComponent("shared.txt"))
      let (documents, root, location) = try await documents([:], route: route)
      try FileManager.default.createSymbolicLink(
        at: root.appendingPathComponent("link.txt"),
        withDestinationURL: outside.appendingPathComponent("shared.txt"))
      let document = await open("link.txt", documents, root, location)
      XCTAssertEqual(document.status, .ready, "\(route)")
      XCTAssertEqual(document.text as String, "shared\n")
      XCTAssertEqual(document.access, .readOnly(.outsideWorkroom), "\(route)")
    }
  }

  // MARK: Shared buffer

  func testTwoViewsShareOneBufferAndOneUndoHistory() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("hello\n".utf8)], route: .local)
    let document = await open("a.txt", documents, root, location)
    let first = View(document)
    let second = View(document)
    XCTAssertIdentical(documents.document(for: document.key), document)

    first.textView.replaceCharacters(in: NSRange(location: 5, length: 0), with: "!")
    XCTAssertEqual(second.textView.string, "hello!\n", "an edit shows in both")
    XCTAssertEqual(document.text as String, "hello!\n")
    XCTAssertTrue(document.isDirty)

    // ⌘Z, as the Edit menu sends it up the responder chain.
    second.textView.perform(NSSelectorFromString("undo:"), with: nil)
    XCTAssertEqual(first.textView.string, "hello\n", "undone from the other view")
    XCTAssertEqual(document.text as String, "hello\n")
    XCTAssertFalse(document.isDirty, "back to what is on disk")

    first.textView.perform(NSSelectorFromString("redo:"), with: nil)
    XCTAssertEqual(second.textView.string, "hello!\n")
    await saved(document)
    XCTAssertFalse(document.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "hello!\n")
    withExtendedLifetime((first, second)) {}
  }

  /// A file whose permissions changed alone while open, then deleted: Save gives it back the
  /// permissions it had last, not the ones it was opened with (#934 review).
  func testARecreatedFileGetsBackThePermissionsItHadLast() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local)
    let url = root.appendingPathComponent("a.txt")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    let document = await open("a.txt", documents, root, location)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    await document.checkDisk()
    try FileManager.default.removeItem(at: url)
    let deleted = await waitUntil { document.disk == .deleted }
    XCTAssertTrue(deleted)
    await document.save()?.value
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
    XCTAssertEqual(mode as? Int, 0o600)
  }
}
