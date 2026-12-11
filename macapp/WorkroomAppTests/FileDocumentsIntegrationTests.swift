import DaemonConnection
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

/// A file tab's buffer end to end (#896): `FileDocuments` over the app's file router and the real
/// daemon, against a temp git repository, on this Mac and with the daemon standing in as a host.
@MainActor
final class FileDocumentsIntegrationTests: DaemonFileIntegrationTestCase {
  /// How a test reaches the file: through the local router, or as a remote host's workroom.
  enum Route { case local, host }

  /// A repository holding `files`, and a `FileDocuments` whose router reaches it by `route`.
  private func documents(
    _ files: [String: Data], route: Route
  ) async throws -> (FileDocuments, URL, RepositoryLocation?) {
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
        localFileWriter: { try XCTUnwrap(connection.files(context: $0) as? FileWriting) })
      return (FileDocuments(router: router), root, nil)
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
      return (FileDocuments(router: router), root, location)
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
    document.edit(in: NSRange(location: 0, length: 0), with: "2")
    await save?.value
    XCTAssertTrue(document.isDirty, "typed after the save's snapshot")
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "1one\n")
    await saved(document)
    XCTAssertFalse(document.isDirty)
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
    let router = RepositoryRouter(connections: manager)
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
    await saved(document)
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
    XCTAssertEqual(notUTF8.status, .ready)
    XCTAssertEqual(notUTF8.access, .readOnly(.notUTF8))
    XCTAssertEqual(notUTF8.text as String, "café\n")

    let env = await open(".env", documents, root, location)
    XCTAssertEqual(env.access, .writable, "an ignored file is editable")
  }

  // MARK: Closing

  func testClosingAsksSaveDontSaveOrCancel() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8), "b.txt": Data("b\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    b.edit(in: NSRange(location: 0, length: 0), with: "2")

    var asked: [String] = []
    let cancelled = await FileCloseGuard.resolve([a, b], documents: documents) { name, _ in
      asked.append(name)
      return .cancel
    }
    XCTAssertFalse(cancelled)
    XCTAssertEqual(asked, ["a.txt"], "Cancel stops at the first file")
    XCTAssertTrue(a.isDirty)

    // Don't Save on the first file, then Cancel on the second: nothing is forgotten.
    let stopped = await FileCloseGuard.resolve([b, a], documents: documents) { name, _ in
      name == "b.txt" ? .dontSave : .cancel
    }
    XCTAssertFalse(stopped)
    XCTAssertIdentical(documents.existing(b.key), b, "a cancelled close forgets nothing")
    XCTAssertTrue(b.isDirty)

    let closes = await FileCloseGuard.resolve([a, b], documents: documents) { name, _ in
      name == "a.txt" ? .save : .dontSave
    }
    XCTAssertTrue(closes)
    XCTAssertFalse(a.isDirty)
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "1a\n")
    XCTAssertNil(documents.existing(b.key), "Don't Save forgets the changes")
    XCTAssertFalse(documents.isDirty(b.key))
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "b\n")
  }

  func testASaveThatFailsKeepsTheTabOpen() async throws {
    let (documents, root, location) = try await documents(
      ["a.txt": Data("a\n".utf8)], route: .local)
    let a = await open("a.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "1")
    try Data("theirs\n".utf8).write(to: root.appendingPathComponent("a.txt"))
    var asked: [FileCloseGuard.Question] = []
    let closes = await FileCloseGuard.resolve([a], documents: documents) { _, question in
      asked.append(question)
      return question == .unsaved ? .save : .cancel
    }
    XCTAssertFalse(closes, "a conflict cancelled leaves the tab open")
    XCTAssertEqual(asked, [.unsaved, .changedOnDisk], "the close asks about the conflict itself")
    XCTAssertTrue(a.isDirty)
    XCTAssertFalse(a.isClosing)

    // Overwrite, from the close's own question, saves and lets the close go ahead.
    let overwritten = await FileCloseGuard.resolve([a], documents: documents) { _, _ in .save }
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
    let closes = await FileCloseGuard.resolve([a], documents: documents) { _, _ in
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

    func documentDidChangeSyntax(_ document: FileDocument) {}
  }
}
