import DaemonConnection
import Defaults
import EditorRules
import TextEngine
import UniformTypeIdentifiers
import WorkroomDomain
import WorkroomGit
import WorkroomVCS
import XCTest
import os

@testable import Workroom

/// A file tab's buffer end to end (#896): `FileDocuments` over the app's file router and the real
/// daemon, against a temp git repository, on this Mac and with the daemon standing in as a host.
@MainActor
final class FileDocumentsIntegrationTests: DaemonFileIntegrationTestCase {
  /// How a test reaches the file: through the local router, or as a remote host's workroom.
  enum Route { case local, host }

  /// A repository holding `files`, and a `FileDocuments` whose router reaches it by `route`.
  private func documents(
    _ files: [String: Data], route: Route, backups: FileBackupStore? = nil,
    writeGate: AsyncStream<Void>? = nil
  ) async throws -> (FileDocuments, URL, RepositoryLocation?) {
    func made(_ router: RepositoryRouter) -> FileDocuments {
      FileDocuments(router: router, backups: backups, backupInterval: .milliseconds(100))
    }
    let root = try gitRepo()
    for (path, data) in files {
      let url = root.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
    }
    let connection = try await startDaemon()
    switch route {
    case .local:
      let router = RepositoryRouter(
        localFiles: { try connection.files(context: $0) },
        localFileWriter: { context in
          if let writeGate { for await _ in writeGate {} }
          return try XCTUnwrap(connection.files(context: context) as? FileWriting)
        })
      return (made(router), root, nil)
    case .host:
      let hostID = UUID()
      let manager = HostConnectionManager()
      let remote = try await DaemonClient.connect(
        host: .remote(hostID), socketPath: daemons.last!.socketPath)
      connections.append(remote)
      _ = try await manager.connect(host: .remote(hostID)) { remote }
      let router = RepositoryRouter(connections: manager)
      let location = try RepositoryLocation.remote(host: hostID, path: root.path)
      try router.register(.init(location: location, sharedLocation: location))
      return (made(router), root, location)
    }
  }

  /// The shipped daemon, and a local connection to it: `connect()`'s, on the main actor.
  private func startDaemon() async throws -> DaemonClient {
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let connection = try await DaemonClient.connect(host: .local, socketPath: daemon.socketPath)
    connections.append(connection)
    return connection
  }

  private func key(_ path: String, _ root: URL, _ location: RepositoryLocation?)
    -> FileDocuments.Key
  {
    FileDocuments.Key(directory: root.path, path: path, location: location)
  }

  private func open(
    _ path: String, _ documents: FileDocuments, _ root: URL, _ location: RepositoryLocation?
  ) async -> FileDocument {
    let document = documents.document(for: key(path, root, location))
    await document.read()
    return document
  }

  private func saved(_ document: FileDocument, overwriting: String? = nil) async {
    await document.save(overwriting: overwriting)?.value
  }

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

  private func waitUntil(_ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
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

  // MARK: Auto save (#931)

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

  // MARK: Changes on disk (#897)

  private func write(_ text: String, to path: String, in root: URL) throws {
    try Data(text.utf8).write(to: root.appendingPathComponent(path))
  }

  private func disk(_ path: String, in root: URL) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
  }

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

  // MARK: Backups (#899)

  /// A backup folder of the test's own.
  private func backupStore() throws -> FileBackupStore {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("backups-\(UUID().uuidString)", isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    return FileBackupStore(folder: folder)
  }

  /// The app launched again: a new set of buffers, over the same files and backups.
  private func relaunch(_ documents: FileDocuments, _ store: FileBackupStore) -> FileDocuments {
    FileDocuments(router: documents.router, backups: store, backupInterval: .milliseconds(100))
  }

  private func backedUp(_ store: FileBackupStore) async -> [FileBackup] {
    await Task.detached { store.load() }.value
  }

  func testBackupCapturesTheRequestedRevisionBeforeFurtherTyping() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 3, length: 0), with: "😀")
    document.backUpNow()
    document.edit(in: NSRange(location: 3, length: 2), with: "two")
    XCTAssertTrue(store.flush())
    XCTAssertEqual(store.load().first?.text, "one😀")
    XCTAssertTrue(documents.flushBackups())
    XCTAssertEqual(store.load().first?.text, "onetwo")
    document.backUpNow()
    document.edit(in: NSRange(location: 3, length: 3), with: "")
    XCTAssertTrue(store.flush())
    XCTAssertTrue(store.load().isEmpty)
  }

  func testADirtyBufferComesBackAfterARelaunchAndUndoTakesItBackToTheFile() async throws {
    for route in [Route.local, .host] {
      let store = try backupStore()
      let (documents, root, location) = try await documents(
        ["a.txt": Data("one\ntwo\n".utf8)], route: route, backups: store)
      let document = await open("a.txt", documents, root, location)
      document.edit(in: NSRange(location: 4, length: 3), with: "2")
      let written = await waitUntil { await self.backedUp(store).count == 1 }
      XCTAssertTrue(written, "\(route)")
      let found = await backedUp(store)
      let backup = try XCTUnwrap(found.first)
      XCTAssertEqual(backup.text, "one\n2\n")
      XCTAssertEqual(backup.key, key("a.txt", root, location))

      let again = relaunch(documents, store)
      let restored = await again.restoreBackups { { _ in .restore } }.value
      XCTAssertEqual(restored, [key("a.txt", root, location)], "\(route)")
      let back = await open("a.txt", again, root, location)
      XCTAssertEqual(back.text as String, "one\n2\n", "\(route)")
      XCTAssertTrue(back.isDirty)
      XCTAssertEqual(back.disk, .inStep)
      XCTAssertGreaterThan(back.edits, 0, "a restored tab is no preview")

      let view = View(back)
      view.textView.perform(NSSelectorFromString("undo:"), with: nil)
      XCTAssertEqual(back.text as String, "one\ntwo\n", "\(route)")
      XCTAssertFalse(back.isDirty)
      XCTAssertTrue(store.flush())
      let removed = await backedUp(store)
      XCTAssertEqual(removed, [], "clean again: the backup goes")
      withExtendedLifetime(view) {}
    }
  }

  func testABackupWaitsForTheIntervalAndFlushWritesItAtOnce() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let slow = FileDocuments(
      router: documents.router, backups: store, backupInterval: .seconds(60))
    let document = await open("a.txt", slow, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertTrue(store.flush())
    let early = await backedUp(store)
    XCTAssertEqual(early, [], "nothing until the interval has passed")
    XCTAssertTrue(slow.flushBackups())
    let flushed = await backedUp(store)
    XCTAssertEqual(flushed.map(\.text), ["xone\n"])
  }

  func testSavingOrDiscardingABufferRemovesItsBackup() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8), "b.txt": Data("two\n".utf8)], route: .local, backups: store)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "x")
    b.edit(in: NSRange(location: 0, length: 0), with: "y")
    XCTAssertTrue(documents.flushBackups())
    let both = await backedUp(store)
    XCTAssertEqual(both.count, 2)
    await a.save()?.value
    documents.discard(b.key)
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  func testABackupWhoseWorkroomIsGoneIsRemovedNotRestored() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertTrue(documents.flushBackups())
    let again = relaunch(documents, store)
    // The workrooms never loaded: nothing is known, so nothing goes.
    let unknown = await again.restoreBackups { nil }.value
    XCTAssertEqual(unknown, [])
    XCTAssertTrue(store.flush())
    let kept = await backedUp(store)
    XCTAssertEqual(kept.count, 1)

    // Its workroom can't be judged now (a volume not mounted): kept, and not restored.
    let held = relaunch(documents, store)
    let notYet = await held.restoreBackups { { _ in .keep } }.value
    XCTAssertEqual(notYet, [])
    XCTAssertNil(held.existing(document.key))
    XCTAssertTrue(store.flush())
    let stillKept = await backedUp(store)
    XCTAssertEqual(stillKept.count, 1)

    let restored = await relaunch(documents, store).restoreBackups { { _ in .remove } }.value
    XCTAssertEqual(restored, [])
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  /// A buffer let go with Don't Save while still dirty backs up nothing more: its edits don't
  /// come back on the next launch (#899 review).
  func testABufferLetGoWritesNoBackup() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    documents.discard(document.key)
    // Still dirty, as after a save that failed once the tab was closed.
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  /// What isn't a backup of this build's, at a backup's name, is never replaced or removed; the
  /// backup counts as not written, so a quit that relies on it asks (#899 review).
  func testABackupNeverReplacesOrRemovesWhatIsntOurs() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
    let foreign = store.folder.appendingPathComponent(FileBackupStore.fileName(for: document.key))
    try Data(#"{"format":99}"#.utf8).write(to: foreign)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertFalse(documents.flushBackups(), "the backup couldn't be written")
    documents.discard(document.key)
    XCTAssertTrue(store.flush())
    XCTAssertEqual(try Data(contentsOf: foreign), Data(#"{"format":99}"#.utf8))
  }

  /// A local backup's folder: there, it is restored; gone, it is removed, unless its workroom is
  /// still listed or its volume isn't mounted, when it is kept (#899 review).
  func testALocalBackupIsRemovedOnlyWhenItsFolderIsSurelyGone() throws {
    let root = try gitRepo()
    func verdict(_ directory: String, _ projects: [Project] = [], volumes: String = "/Volumes")
      -> FileBackupVerdict
    {
      LaunchBackups.verdict(
        on: FileDocuments.Key(directory: directory, path: "a.txt", location: nil), in: projects,
        volumes: volumes)
    }
    XCTAssertEqual(verdict(root.path), .restore)
    let gone = root.appendingPathComponent("gone").path
    XCTAssertEqual(verdict(gone), .remove)
    XCTAssertEqual(verdict(gone, [Project(path: gone, vcs: "git", workrooms: [])]), .keep)
    // On a volume: its mount point there means the folder is gone; not there, not mounted yet.
    XCTAssertEqual(
      verdict(root.path + "/gone", volumes: root.deletingLastPathComponent().path),
      .remove)
    XCTAssertEqual(verdict("/Volumes/NoSuchDrive-\(UUID())/work"), .keep)
  }

  /// The file changed, or went, while the app was gone: the restored buffer says so, as #897's
  /// banners do, and a file that now holds the backed-up text makes it clean.
  func testARestoreOverAChangedOrDeletedFileShowsItOnDisk() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8), "b.txt": Data("two\n".utf8), "c.txt": Data("three\n".utf8)],
      route: .local, backups: store)
    for path in ["a.txt", "b.txt", "c.txt"] {
      let document = await open(path, documents, root, location)
      document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    }
    XCTAssertTrue(documents.flushBackups())
    try write("theirs\n", to: "a.txt", in: root)
    try FileManager.default.removeItem(at: root.appendingPathComponent("b.txt"))
    try write("mine three\n", to: "c.txt", in: root)

    let again = relaunch(documents, store)
    _ = await again.restoreBackups { { _ in .restore } }.value
    let a = await open("a.txt", again, root, location)
    XCTAssertEqual(a.text as String, "mine one\n")
    XCTAssertEqual(a.disk, .changed(FileContents.sha256(of: Data("theirs\n".utf8))))
    XCTAssertEqual(a.diskText, "theirs\n")
    XCTAssertTrue(a.isDirty)
    let b = await open("b.txt", again, root, location)
    XCTAssertEqual(b.text as String, "mine two\n")
    XCTAssertEqual(b.disk, .deleted)
    XCTAssertTrue(b.isDirty)
    await b.save()?.value
    XCTAssertEqual(try disk("b.txt", in: root), "mine two\n", "Save creates it again")
    let c = await open("c.txt", again, root, location)
    XCTAssertFalse(c.isDirty, "the file holds the backed-up text")
    XCTAssertEqual(c.disk, .inStep)

    // Keep Mine, then save: the changed file is replaced.
    a.keepMine()
    await a.save()?.value
    XCTAssertEqual(try disk("a.txt", in: root), "mine one\n")
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  func testTextKeptOverBinaryContentsStillSavesAfterRestore() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    let binary = Data([0, 1, 2])
    try binary.write(to: root.appendingPathComponent("a.txt"))
    await document.checkDisk()
    XCTAssertEqual(document.disk, .changed(FileContents.sha256(of: binary)))
    document.keepMine()
    XCTAssertTrue(documents.flushBackups())

    let again = relaunch(documents, store)
    _ = await again.restoreBackups { { _ in .restore } }.value
    let restored = await open("a.txt", again, root, location)
    XCTAssertTrue(restored.isEditable)
    XCTAssertTrue(restored.isDirty)
    XCTAssertEqual(restored.disk, .inStep)
    await saved(restored)
    XCTAssertFalse(restored.isDirty)
    XCTAssertEqual(try disk("a.txt", in: root), "mine one\n")
  }

  /// A host that can't be reached at launch: the text comes back, dirty, and is checked against
  /// the file once it can be read.
  func testARestoreThatCantReadTheFileShowsTheTextDirty() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .host, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertTrue(documents.flushBackups())
    // A router that knows no host: every read fails as for one offline.
    let again = FileDocuments(
      router: RepositoryRouter(connections: HostConnectionManager()),
      backups: store, backupInterval: .milliseconds(100))
    _ = await again.restoreBackups { { _ in .restore } }.value
    let back = await open("a.txt", again, root, location)
    XCTAssertEqual(back.status, .ready)
    XCTAssertEqual(back.text as String, "xone\n")
    XCTAssertTrue(back.isDirty)
    XCTAssertEqual(back.disk, .inStep)
  }

  /// A view on a document, as `FileTextView` makes one: it shows the text, joins the buffer and
  /// hands its edits back.
  private final class View: @MainActor TextViewDelegate, FileDocumentView {
    let textView: TextView
    let document: FileDocument

    init(_ document: FileDocument) {
      self.document = document
      textView = TextView(string: "")
      textView.delegate = self
      textView.setText(document.text as String)
      document.attach(textView, listener: self)
    }

    func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
      document.didEdit(in: range, with: string, from: textView)
    }

    func documentDidReplaceText(_ document: FileDocument) {
      textView.setText(document.text as String)
    }

    var onSyntaxChange: ((FileDocument) -> Void)?
    func documentDidChangeSyntax(_ document: FileDocument) { onSyntaxChange?(document) }
  }
}
