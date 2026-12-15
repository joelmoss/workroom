import DaemonConnection
import EditorRules
import WorkroomVCS
import XCTest

@testable import Workroom

/// A test-only candidate. Discover edits from the two snapshots, without knowing where the
/// fixture was edited. Offsets are in the original file's bytes, including any BOM and CRLF.
private struct SavePatch: Codable {
  struct Change: Codable {
    let start: Int
    let end: Int
    let bytes: Data
  }

  let path: String
  let baseHash: String
  let resultHash: String
  let changes: [Change]

  /// Skip identical runs in blocks. At a difference, look for a short matching passage ahead
  /// to get back in step even after insertions or deletions. Cap the work for bulk rewrites.
  static func encode(path: String, baseHash: String, saved: String, target: Data) throws -> Data? {
    let base = Data(saved.utf8)
    var changes: [Change] = []
    var old = 0
    var new = 0
    while old < base.count || new < target.count {
      base.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
        target.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
          for size in [4096, 64, 1] {
            while old + size <= a.count, new + size <= b.count,
              memcmp(a.baseAddress! + old, b.baseAddress! + new, size) == 0
            {
              old += size
              new += size
            }
          }
        }
      }
      if old == base.count && new == target.count { break }
      guard changes.count < 128 else { return nil }
      let oldEnd: Int
      let newEnd: Int
      if target.count - new < 96 {
        oldEnd = base.count
        newEnd = target.count
      } else {
        newEnd = new + 32
        let anchor = target[newEnd..<(newEnd + 64)]
        guard let match = base.range(of: anchor, in: old..<min(old + 4096, base.count)) else {
          return nil
        }
        oldEnd = match.lowerBound
      }
      changes.append(Change(start: old, end: oldEnd, bytes: target.subdata(in: new..<newEnd)))
      old = oldEnd
      new = newEnd
    }
    let patch = SavePatch(
      path: path, baseHash: baseHash, resultHash: FileContents.sha256(of: target), changes: changes)
    let encoded = try JSONEncoder().encode(patch)
    return encoded.count < target.count / 4 ? encoded : nil
  }

  func apply(to base: Data) throws -> Data {
    let hash = FileContents.sha256(of: base)
    guard hash == baseHash else { throw FileServiceError.conflict(diskSHA256: hash) }
    var result = Data(capacity: base.count)
    var cursor = 0
    for change in changes {
      guard cursor <= change.start, change.start <= change.end, change.end <= base.count else {
        throw CocoaError(.fileReadCorruptFile)
      }
      result.append(base[cursor..<change.start])
      result.append(change.bytes)
      cursor = change.end
    }
    result.append(base[cursor...])
    guard FileContents.sha256(of: result) == resultHash else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return result
  }
}

/// Compare only the write leg: prepared bytes to acknowledgement. The app's snapshot,
/// configuration and formatting costs are shared and timed by testRemoteOpenAndSave.
/// The full write goes through the real remote provider. For patches the relay charges one
/// RTT and the patch upload. Reconstruct on the host side, then pay for an extra local v7
/// transfer to the real daemon so both arms include its guard, sync and atomic replacement.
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
    let (local, daemon) = try await connect()
    let localFiles = try await daemonFiles(folder, connection: local)
    let localWriter = try XCTUnwrap(localFiles as? FileWriting)
    let id = UUID()
    let remote = try await DaemonClient.connect(
      host: .remote(id), stream: link.spawn(daemon.socketPath, trace: trace))
    connections.append(remote)
    XCTAssertEqual(remote.fileVersion, 7)
    let location = try RepositoryLocation.remote(host: id, path: folder.path)
    let files = try remote.files(context: FileContext(location: location, sharedLocation: nil))
    let remoteWriter = try XCTUnwrap(files as? FileWriting)
    let stream = try link.echoStream()
    defer { stream.end() }
    _ = try await Transfer.transfer(Data([0]), on: stream)
    let corpus = try editorSource()
    let path = "benchmark.txt"
    let url = folder.appendingPathComponent(path)
    var fullWrites = 0
    for size in [16_000, 256_000, 1_000_000, 4_000_000, 8_000_000] {
      let end = try XCTUnwrap(corpus.prefix(size).lastIndex(of: 10))
      let source = Data(corpus.prefix(end + 1))
      let edits: [Edit] =
        size == 256_000 || size == 8_000_000
        ? [.single, .distant, .format, .rewrite] : [.single]
      for edit in edits {
        let (base, target) = try edit.pair(source)
        let saved = try XCTUnwrap(String(data: base, encoding: .utf8))
        let hash = FileContents.sha256(of: base)
        let expected = FileContents.sha256(of: target)
        XCTAssertNotEqual(hash, expected)
        var samples = FileBenchmarkSamples()
        // Alternate order, restoring identical guarded bytes before every timed write.
        for index in 0..<5 {
          for candidate in index.isMultiple(of: 2) ? [false, true] : [true, false] {
            try base.write(to: url)
            let start = ContinuousClock.now
            let patch =
              candidate
              ? try SavePatch.encode(path: path, baseHash: hash, saved: saved, target: target) : nil
            let prepared = ContinuousClock.now
            let result: FileWriteResult
            if let patch {
              let received = try await Transfer.transfer(patch, on: stream)
              let delivered = ContinuousClock.now
              let decoded = try JSONDecoder().decode(SavePatch.self, from: received)
              let restored = try decoded.apply(to: Data(contentsOf: url))
              let assembled = ContinuousClock.now
              result = try await localWriter.write(
                path: path, content: restored, expecting: .sha256(decoded.baseHash))
              samples.add("patch_bytes", Double(patch.count))
              samples.add("link_ms", (delivered - prepared) / .milliseconds(1))
              samples.add("rebuild_ms", (assembled - delivered) / .milliseconds(1))
            } else {
              result = try await remoteWriter.write(
                path: path, content: target, expecting: .sha256(hash))
            }
            let finish = ContinuousClock.now
            if candidate {
              XCTAssertEqual(patch == nil, edit == .rewrite)
              samples.add("diff_ms", (prepared - start) / .milliseconds(1))
              samples.add("candidate_ms", (finish - start) / .milliseconds(1))
              samples.add("fallback", patch == nil ? 1 : 0)
            } else {
              samples.add("full_ms", (finish - start) / .milliseconds(1))
            }
            if patch == nil {
              fullWrites += 1
              let lines = try Data(contentsOf: trace).split(separator: 10)
              XCTAssertEqual(lines.count, fullWrites)
              let exchange = try JSONDecoder().decode(
                Transfer.Exchange.self, from: XCTUnwrap(lines.last))
              XCTAssertEqual(exchange.method, "write")
              if !candidate { samples.add("full_bytes", Double(exchange.size)) }
            }
            XCTAssertEqual(result.sha256, expected)
            XCTAssertEqual(result.size, target.count)
            XCTAssertEqual(try Data(contentsOf: url), target)
          }
        }
        samples.report("delta \(size) \(edit.rawValue) \(link.label)")
      }
    }
    await remote.close()
    await local.close()
  }
}
