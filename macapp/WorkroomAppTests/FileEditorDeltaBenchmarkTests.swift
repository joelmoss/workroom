import DaemonConnection
import EditorRules
import WorkroomVCS
import XCTest

@testable import Workroom

/// Compare only the write leg: prepared bytes to acknowledgement. The app's snapshot,
/// configuration and formatting costs are shared and timed by testRemoteOpenAndSave.
/// Both arms use the same real daemon and remote connection. Only the availability of
/// the saved bytes differs. Count the complete request including the header and framing.
final class FileEditorDeltaBenchmarkTests: DaemonFileIntegrationTestCase {
  private typealias Transfer = FileEditorTransferBenchmarkTests

  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run make app-bench-file-editor")
  }

  func testFastLink() async throws { try await measure(.fast) }
  func testStandardLink() async throws { try await measure(.standard) }
  func testLongHaulLink() async throws { try await measure(.init(rtt: 150, mbps: 10)) }

  private enum Edit: String {
    case single, distant, format, rewrite

    func pair(_ source: Data) throws -> (base: Data, target: Data) {
      // Edit at complete lines of the tracked source, never in the middle of a UTF-8 scalar.
      func line(_ fraction: Int) throws -> Int {
        try XCTUnwrap(source.prefix(source.count * fraction / 100).lastIndex(of: 10)) + 1
      }
      var base = source
      var target = source
      switch self {
      case .single:
        let start = try line(50)
        let digit = try XCTUnwrap(source[start...].firstIndex { (48...57).contains($0) })
        target[digit] = source[digit] == 57 ? 48 : source[digit] + 1
      case .distant:
        target.insert(contentsOf: "// second change\n".utf8, at: try line(95))
        target.insert(contentsOf: "// café 👋\n".utf8, at: try line(5))
      case .format:
        // Save a file that needs trimming throughout and a final newline.
        for percent in stride(from: 96, through: 3, by: -3) {
          base.insert(contentsOf: " \t".utf8, at: try line(percent) - 1)
        }
        base.removeLast()
        let text = String(decoding: base, as: UTF8.self)
        let edits = SaveRules(true, true).edits(for: text)
        target = Data(SaveRules.applying(edits, to: text).utf8)
      case .rewrite:
        let middle = try line(50)
        target = Data(source[middle...]) + source[..<middle]
      }
      return (base, target)
    }
  }

  private func measure(_ link: FileBenchmarkLink) async throws {
    let folder = try gitRepo().resolvingSymlinksInPath()
    let trace = try root().appendingPathComponent("writes.jsonl")
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let id = UUID()
    let remote = try await DaemonClient.connect(
      host: .remote(id), stream: link.spawn(daemon.socketPath, trace: trace))
    connections.append(remote)
    XCTAssertGreaterThanOrEqual(remote.fileVersion, DaemonFileVersion.deltaWrites)
    let location = try RepositoryLocation.remote(host: id, path: folder.path)
    let files = try remote.files(context: FileContext(location: location, sharedLocation: nil))
    let remoteWriter = try XCTUnwrap(files as? FileWriting)
    let corpus = try editorSource()
    let path = "benchmark.txt"
    let url = folder.appendingPathComponent(path)
    var writes = 0
    for size in [16_000, 256_000, 1_000_000, 4_000_000, 8_000_000] {
      let end = try XCTUnwrap(corpus.prefix(size).lastIndex(of: 10))
      let source = Data(corpus.prefix(end + 1))
      let edits: [Edit] =
        size == 256_000 || size == 8_000_000
        ? [.single, .distant, .format, .rewrite] : [.single]
      for edit in edits {
        let (base, target) = try edit.pair(source)
        let saved = try XCTUnwrap(String(data: base, encoding: .utf8))
        let supply: @Sendable () -> Data = { Data(saved.utf8) }
        let hash = FileContents.sha256(of: base)
        let expected = FileContents.sha256(of: target)
        XCTAssertNotEqual(hash, expected)
        var samples = FileBenchmarkSamples()
        // Alternate order, restoring identical guarded bytes before every timed write.
        for index in 0..<5 {
          for candidate in index.isMultiple(of: 2) ? [false, true] : [true, false] {
            try base.write(to: url)
            let start = ContinuousClock.now
            let result = try await remoteWriter.write(
              path: path, content: target, expecting: .sha256(hash), base: candidate ? supply : nil)
            let finish = ContinuousClock.now
            writes += 1
            let lines = try Data(contentsOf: trace).split(separator: 10)
            XCTAssertEqual(lines.count, writes)
            let exchange = try JSONDecoder().decode(
              Transfer.Exchange.self, from: XCTUnwrap(lines.last))
            XCTAssertEqual(exchange.method, "write")
            let delta = candidate && size > 16_000 && edit != .rewrite
            XCTAssertEqual(exchange.payload == "delta", delta)
            let arm = candidate ? "auto" : "full"
            samples.add("\(arm)_ms", (finish - start) / .milliseconds(1))
            samples.add("\(arm)_bytes", Double(exchange.size))
            samples.add("\(arm)_daemon_ms", (exchange.reply - exchange.sent) * 1000)
            XCTAssertEqual(result.sha256, expected)
            XCTAssertEqual(result.size, target.count)
            XCTAssertEqual(try Data(contentsOf: url), target)
          }
        }
        samples.report("delta \(size) \(edit.rawValue) \(link.label)")
      }
    }
    await remote.close()
  }
}
