import DaemonConnection
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

/// Run separately from the paint benchmarks so an 8 MB transfer can't skew typing.
@MainActor
final class FileEditorBenchmarkTests: DaemonFileIntegrationTestCase {
  private var samples: [String: [Double]] = [:]
  private var medianBudgets: [String: Double] = [:]

  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run make app-bench-file-editor")
  }

  private func record(_ name: String, since start: DispatchTime, budget: Double? = nil) {
    samples[name, default: []].append(
      Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
    medianBudgets[name] = budget
  }

  private func report() {
    for name in samples.keys.sorted() {
      let sorted = samples[name]!.sorted()
      let p99 = sorted.count >= 100 ? ", p99 \(sorted[sorted.count - sorted.count / 100 - 1])" : ""
      print(
        "editor \(name): median \(sorted[sorted.count / 2])\(p99), max \(sorted.last!), n=\(sorted.count)"
      )
      if let budget = medianBudgets[name] {
        XCTAssertLessThan(sorted[sorted.count / 2], budget, name)
      }
    }
  }

  private func bytes(_ size: Int, ascii: Bool = false) -> Data {
    let line = ascii ? "let text = \"a sample value\"\n" : "let text = \"こんにちは κόσμε 👋\"\n"
    return Data((String(repeating: line, count: size / line.utf8.count) + "unique-marker a\n").utf8)
  }

  func testEqualLengthEditing() throws {
    for ascii in [true, false] {
      let kind = ascii ? "ASCII" : "multilingual"
      let document = FileDocument(
        key: .init(directory: "/nowhere", path: "bench.txt", location: nil), owner: nil)
      defer { document.close() }
      document.apply(FileContents(data: bytes(8_000_000, ascii: ascii), access: .writable))
      let view = TextView(string: document.snapshot)
      let listener = Listener(document)
      view.delegate = listener
      document.attach(view, listener: listener)
      defer { withExtendedLifetime(listener) {} }
      let middle = document.text.lineRange(
        for: NSRange(location: document.length / 2, length: 0)
      ).location
      for position in [0, middle, document.length - 2] {
        for _ in 0..<100 {
          view.selectionManager.setSelectedRange(NSRange(location: position, length: 1))
          let start = DispatchTime.now()
          view.insertText("x")
          record("\(kind) replace at \(position) ms", since: start, budget: 8)
          XCTAssertTrue(document.isDirty)
          let undo = DispatchTime.now()
          view.undoManager?.undo()
          record("\(kind) undo to clean ms", since: undo, budget: 8)
          XCTAssertFalse(document.isDirty)
        }
      }
    }
    report()
  }

  private final class Listener: @MainActor TextViewDelegate, FileDocumentView {
    let document: FileDocument
    init(_ document: FileDocument) { self.document = document }
    func textView(_ view: TextView, didReplaceContentsIn range: NSRange, with string: String) {
      document.didEdit(in: range, with: string, from: view)
    }
    func documentDidReplaceText(_ document: FileDocument) {}
    func documentDidChangeSyntax(_ document: FileDocument) {}
  }

  /// Leave one replacement unsaved, edit another line near EOF, then undo both.
  /// Repeating the pair exercises the whole dirty interval, not just the first edit.
  func testDistantEdits() throws {
    for ascii in [true, false] {
      let kind = ascii ? "ASCII" : "multilingual"
      let document = FileDocument(
        key: .init(directory: "/nowhere", path: "bench.txt", location: nil), owner: nil)
      defer { document.close() }
      document.apply(FileContents(data: bytes(8_000_000, ascii: ascii), access: .writable))
      let view = TextView(string: document.snapshot)
      let listener = Listener(document)
      view.delegate = listener
      document.attach(view, listener: listener)
      defer { withExtendedLifetime(listener) {} }
      let earlier = document.text.lineRange(
        for: NSRange(location: document.length - 131_072, length: 0)
      ).location
      for _ in 0..<100 {
        view.selectionManager.setSelectedRange(NSRange(location: earlier, length: 1))
        view.insertText("x")
        view.selectionManager.setSelectedRange(NSRange(location: document.length - 2, length: 1))
        let edit = DispatchTime.now()
        view.insertText("y")
        record("\(kind) distant replacement ms", since: edit, budget: 4)
        XCTAssertTrue(document.isDirty)
        let undo = DispatchTime.now()
        view.undoManager?.undo()
        record("\(kind) distant undo still dirty ms", since: undo, budget: 4)
        XCTAssertTrue(document.isDirty)
        let clean = DispatchTime.now()
        view.undoManager?.undo()
        record("\(kind) distant undo to clean ms", since: clean, budget: 4)
        XCTAssertFalse(document.isDirty)
      }
    }
    report()
  }

  /// Eight misses arrive faster than one full scan. Measure the time to retire obsolete
  /// workers independently of the last query, and CPU across the whole burst.
  func testOverlappingFind() async throws {
    func cpuMilliseconds() -> Double {
      var usage = rusage()
      getrusage(RUSAGE_SELF, &usage)
      return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
    }
    let document = FileDocument(
      key: .init(directory: "/nowhere", path: "bench.txt", location: nil), owner: nil)
    defer { document.close() }
    document.apply(FileContents(data: bytes(8_000_000), access: .writable))
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    let find = FileFindModel()
    find.open()
    find.setSource(document: document, key: 1)
    for _ in 0..<11 {
      var superseded: [Task<Void, Never>] = []
      let cpu = cpuMilliseconds()
      for index in 0..<8 {
        find.setNeedle("not-present-\(index)")
        superseded.append(try XCTUnwrap(find.pendingSearch))
        try await Task.sleep(for: .milliseconds(10))
      }
      let last = DispatchTime.now()
      find.setNeedle("let")
      let drain = Task { @MainActor in
        for task in superseded { await task.value }
        self.record("Find stale workers drained ms", since: last, budget: 15)
      }
      await find.pendingSearch?.value
      record("Find final results ms", since: last)
      await drain.value
      samples["Find burst process CPU ms", default: []].append(cpuMilliseconds() - cpu)
      XCTAssertEqual(find.matches.count, FileFind.matchCap)
      XCTAssertEqual(find.currentMatch?.textRange, NSRange(location: 1, length: 3))
    }
    find.close()
    report()
  }

  func testBackupAndFind() async throws {
    let store = FileBackupStore(folder: try root())
    let documents = FileDocuments(backups: store, backupInterval: .seconds(60))
    let folder = try gitRepo()
    let document = documents.document(
      for: .init(directory: folder.path, path: "bench.txt", location: nil))
    document.apply(FileContents(data: bytes(8_000_000), access: .writable))
    document.edit(in: NSRange(location: 0, length: 0), with: "b")
    for _ in 0..<11 {
      let start = DispatchTime.now()
      document.backUpNow()
      record("backup capture ms", since: start, budget: 1)
      let flushed = await Task.detached { store.flush() }.value
      record("backup through flush ms", since: start)
      XCTAssertTrue(flushed)
    }
    let backups = await Task.detached { store.load() }.value
    XCTAssertEqual(backups.first?.text, document.snapshot)

    let find = FileFindModel()
    find.open()
    find.setSource(document: document, key: 1)
    for needle in ["", "unique-marker", "not-present", "let"] {
      find.setNeedle(needle)
      await find.pendingSearch?.value
      for _ in 0..<11 {
        document.edit(in: NSRange(location: 0, length: 0), with: "x")
        let start = DispatchTime.now()
        find.updateSource(document: document, key: 1)
        record("find '\(needle)' capture ms", since: start, budget: 1)
        await find.pendingSearch?.value
        record("find '\(needle)' through results ms", since: start)
        XCTAssertEqual(
          find.matches.count, needle == "let" ? 5000 : needle == "unique-marker" ? 1 : 0)
      }
    }
    find.close()
    report()
  }

  /// Restore the first unsaved edit near EOF, including the local read and the undo step.
  func testBackupRestore() async throws {
    let folder = try gitRepo()
    let data = bytes(8_000_000)
    try data.write(to: folder.appendingPathComponent("bench.txt"))
    let key = FileDocuments.Key(directory: folder.path, path: "bench.txt", location: nil)
    let backup = FileBackup(
      key: key, text: String(decoding: data.dropLast(2), as: UTF8.self) + "b\n",
      baseSHA256: FileContents.sha256(of: data), byteOrderMark: false, mode: nil, deleted: false)
    let router = RepositoryRouter(localFiles: nil)
    for _ in 0..<7 {
      let documents = FileDocuments(router: router)
      let document = documents.document(for: key)
      let start = DispatchTime.now()
      var last = start.uptimeNanoseconds
      var gap: UInt64 = 0
      func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        gap = max(gap, now - last)
        last = now
      }
      let ticker = Task { @MainActor in
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(1))
          tick()
        }
      }
      XCTAssertTrue(document.beginRestore(backup))
      await document.restoreSettled()
      tick()
      ticker.cancel()
      record("restore from decoded backup ms", since: start)
      samples["restore longest main actor gap ms", default: []].append(Double(gap) / 1e6)
      await ticker.value
      XCTAssertTrue(document.isDirty)
      XCTAssertEqual(document.text.substring(from: document.length - 2), "b\n")
      XCTAssertEqual(document.undoManager.undoCount, 1)
    }
    report()
  }

  func testFileChecksAndConfiguration() async throws {
    let folder = try gitRepo()
    let path = "a/b/c/d/e/f/g/h/i/j/k/l/bench.txt"
    let url = folder.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes(8_000_000).write(to: url)
    try Data("root=true\n[*]\nindent_size=7\n".utf8).write(
      to: folder.appendingPathComponent(".editorconfig"))
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let local = try await DaemonClient.connect(host: .local, socketPath: daemon.socketPath)
    connections.append(local)
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Scripts/file-benchmark-relay.py")
    let stream = try HostStream.spawn(
      URL(fileURLWithPath: "/usr/bin/python3"), [script.path, daemon.socketPath, "50", "50"],
      environment: [:], handshakeTimeout: 10, purpose: .connection)
    let id = UUID()
    let remote = try await DaemonClient.connect(host: .remote(id), stream: stream)
    connections.append(remote)
    let manager = HostConnectionManager()
    _ = try await manager.connect(host: .remote(id)) { remote }
    for connection in [local, remote] {
      let slow = connection === remote
      let label = slow ? "50ms 50Mbps" : "local"
      let location = slow ? try RepositoryLocation.remote(host: id, path: folder.path) : nil
      let router = RepositoryRouter(
        connections: manager, localFiles: { try local.files(context: $0) })
      let documents = FileDocuments(router: router)
      let document = documents.document(
        for: .init(directory: folder.path, path: path, location: location))
      let start = DispatchTime.now()
      await document.read()
      record("\(label) open to ready ms", since: start)
      XCTAssertEqual(document.status, .ready)
      await document.checkDisk()  // finish the initial configuration and watch traffic
      let revision = document.revision
      medianBudgets["\(label) unchanged reply bytes"] = 1024
      for _ in 0..<7 {
        let before = connection.bytesReceived
        let check = DispatchTime.now()
        await document.checkDisk()
        record("\(label) unchanged 8 MB ms", since: check)
        samples["\(label) unchanged reply bytes", default: []].append(
          Double(connection.bytesReceived - before))
        XCTAssertEqual(document.revision, revision)
      }
      for depth in [0, 3, 6, 12] {
        let relative = path.split(separator: "/").prefix(depth) + ["bench.txt"]
        let key = FileDocuments.Key(
          directory: folder.path, path: relative.joined(separator: "/"), location: location)
        var missed = 0
        for _ in 0..<11 {
          let before = connection.bytesReceived
          let start = DispatchTime.now()
          let rules = await EditorConfigReader.properties(for: key, router: router)
          record("\(label) config depth \(depth) ms", since: start)
          samples["\(label) config depth \(depth) reply bytes", default: []].append(
            Double(connection.bytesReceived - before))
          if rules?.indentSize != .columns(7) { missed += 1 }
        }
        print("editor \(label) config depth \(depth) missing root rule: \(missed)/11")
        XCTAssertEqual(missed, 0)
      }
    }
    await remote.close()
    report()
  }
}
