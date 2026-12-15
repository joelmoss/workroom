import DaemonConnection
import EditorRules
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

struct FileBenchmarkLink {
  static let macapp = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent()
  static let standard = Self(rtt: 50, mbps: 50)
  static let fast = Self(rtt: 10, mbps: 250)
  let rtt: Int
  let mbps: Int
  var label: String { "\(rtt)ms \(mbps)Mbps" }

  func spawn(_ socket: String, trace: URL? = nil) throws -> HostStream {
    let script = Self.macapp.appendingPathComponent("Scripts/file-benchmark-relay.py")
    var arguments = [script.path, socket, String(rtt), String(mbps)]
    if let trace { arguments.append(trace.path) }
    return try HostStream.spawn(
      URL(fileURLWithPath: "/usr/bin/python3"), arguments, environment: [:],
      handshakeTimeout: 10, purpose: .connection)
  }

  func echoStream() throws -> HostStream {
    let stream = try spawn("--echo")
    var timeout = timeval(tv_sec: 15, tv_usec: 0)
    for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
      XCTAssertEqual(
        setsockopt(
          stream.descriptor, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size)), 0
      )
    }
    return stream
  }
}

extension DaemonFileIntegrationTestCase {
  /// Repetition makes compression look artificially cheap. Use distinct, tracked source from
  /// this checkout, and report the digest so different revisions can be told apart.
  func editorSource(limit: Int = 8_000_000) throws -> Data {
    let repo = FileBenchmarkLink.macapp.deletingLastPathComponent()
    let files = try run(
      "git", ["ls-files", "macapp/WorkroomApp/Core/*.swift", "vcs/crates/workroomd/src/*.rs"],
      at: repo)
    var data = Data()
    for path in files.split(separator: "\n") {
      data.append(try Data(contentsOf: repo.appendingPathComponent(String(path))))
      if data.count >= limit { break }
    }
    XCTAssertGreaterThanOrEqual(data.count, limit)
    let result = Data(data.prefix(limit))
    print("editor corpus \(result.count) bytes sha256=\(FileContents.sha256(of: result))")
    return result
  }
}

struct FileBenchmarkSamples {
  var values: [String: [Double]] = [:]

  mutating func add(_ name: String, _ value: Double) {
    values[name, default: []].append(value)
  }

  func report(_ label: String) {
    let medians = values.keys.sorted().map { key in
      let samples = values[key]!.sorted()
      let median = (samples[(samples.count - 1) / 2] + samples[samples.count / 2]) / 2
      return "\(key)=\(String(format: "%.2f", median))"
    }
    print(
      "editor \(label) n=\(values.values.first!.count) medians: \(medians.joined(separator: ", "))"
    )
  }
}

/// The first test times real file operations. The second isolates candidate payload formats
/// on the same links, without changing either end of the daemon protocol.
@MainActor
final class FileEditorTransferBenchmarkTests: DaemonFileIntegrationTestCase {
  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run make app-bench-file-editor")
  }

  struct Exchange: Decodable {
    let method: String
    let payload: String?
    let start, sent, reply, delivered: Double
    let size: Int
  }

  func testRemoteOpenAndSave() async throws {
    let corpus = try editorSource()
    // Normalize tracked source once, outside the timings. Only the last edit should
    // determine whether a save needs formatting, even if the checkout has trailing spaces.
    let source = String(decoding: corpus, as: UTF8.self)
    let edits = SaveRules(true, false).edits(for: source)
    let clean = Data(SaveRules.applying(edits, to: source).utf8)
    for link in [FileBenchmarkLink.standard, .fast] {
      try await measureRemote(clean, link: link)
    }
  }

  private func measureRemote(_ corpus: Data, link: FileBenchmarkLink) async throws {
    let folder = try gitRepo()
    let trace = try root().appendingPathComponent("saves.jsonl")
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let stream = try link.spawn(daemon.socketPath, trace: trace)
    let id = UUID()
    let connection = try await DaemonClient.connect(host: .remote(id), stream: stream)
    connections.append(connection)
    let manager = HostConnectionManager()
    _ = try await manager.connect(host: .remote(id)) { connection }
    let location = try RepositoryLocation.remote(host: id, path: folder.path)
    let router = RepositoryRouter(connections: manager)
    let documents = FileDocuments(router: router)
    let config = "root=true\n[*]\ntrim_trailing_whitespace=false\ninsert_final_newline=true\n"
    try Data(config.utf8).write(to: folder.appendingPathComponent(".editorconfig"))
    var saves = 0
    let sizes = [16_000, 256_000, 512_000, 1_000_000, 2_000_000, 4_000_000, 8_000_000]
    for (size, format) in sizes.flatMap({ [($0, true), ($0, false)] }) {
      // Stop at a complete line. A .txt suffix keeps grammar work out of the transfer timing.
      let end = try XCTUnwrap(corpus.prefix(size - 16).lastIndex(of: 10))
      let bytes = Data(corpus.prefix(end + 1))
      var samples = FileBenchmarkSamples()
      for index in 0..<5 {
        let name = "file-\(size)-\(format)-\(index).txt"
        let url = folder.appendingPathComponent(name)
        try bytes.write(to: url)
        let key = FileDocuments.Key(directory: folder.path, path: name, location: location)
        let document = documents.document(for: key)
        defer { documents.discard(key) }
        let before = connection.bytesReceived
        let open = ContinuousClock.now
        await document.read()
        samples.add("open_ms", (ContinuousClock.now - open) / .milliseconds(1))
        samples.add("read_bytes", Double(connection.bytesReceived - before))
        XCTAssertEqual(document.status, .ready)
        await document.checkDisk()
        let edit = "// edit \(index)" + (format ? "" : "\n")
        document.edit(in: NSRange(location: document.length, length: 0), with: edit)
        let start = ContinuousClock.now
        let save = try XCTUnwrap(document.save())
        samples.add("capture_ms", (ContinuousClock.now - start) / .milliseconds(1))
        await save.value
        samples.add("save_ms", (ContinuousClock.now - start) / .milliseconds(1))
        XCTAssertNil(document.saveFailure)
        XCTAssertFalse(document.isDirty)
        let saved = bytes + Data("// edit \(index)\n".utf8)
        XCTAssertEqual(try Data(contentsOf: url), saved)
        XCTAssertEqual(document.savedSHA256, FileContents.sha256(of: saved))

        let lines = try Data(contentsOf: trace).split(separator: 10)
        saves += 1
        XCTAssertEqual(lines.count, saves * 3, "open lookup, save lookup and acknowledgement")
        let exchanges = try lines.suffix(2).map {
          try JSONDecoder().decode(Exchange.self, from: $0)
        }
        let write = try XCTUnwrap(exchanges.first { $0.method == "write" })
        let config = try XCTUnwrap(exchanges.first { $0.method == "read_configs" })
        if format { XCTAssertLessThanOrEqual(config.delivered, write.start) }
        if size > 65_536 {
          XCTAssertEqual(write.payload, "delta")
          XCTAssertLessThan(write.size, saved.count)
        }
        samples.add("config_ms", (config.delivered - config.start) * 1000)
        samples.add("after_config_before_upload_ms", max(0, write.start - config.delivered) * 1000)
        samples.add(
          "overlap_ms",
          max(0, min(write.delivered, config.delivered) - max(write.start, config.start)) * 1000)
        samples.add("upload_ms", (write.sent - write.start) * 1000)
        samples.add("daemon_ms", (write.reply - write.sent) * 1000)
        samples.add("ack_ms", (write.delivered - write.reply) * 1000)
        samples.add("write_bytes", Double(write.size))
      }
      samples.report("remote \(bytes.count) bytes \(format ? "format" : "ready") \(link.label)")
    }
    await connection.close()
  }

  private struct Body: Codable { let content: Data }

  /// Echo a single bulk payload, charging one RTT and one transfer. Read concurrently with
  /// writing so neither socket buffer has to hold the entire file.
  private nonisolated static func transfer(_ data: Data, on stream: HostStream) async throws -> Data
  {
    let fd = stream.descriptor
    async let send: Void = runBlocking {
      try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
    }
    let result = try await runBlocking {
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      var received = Data(capacity: data.count)
      while received.count < data.count {
        let count = min(64 * 1024, data.count - received.count)
        guard let next = try handle.read(upToCount: count), !next.isEmpty
        else { throw CocoaError(.fileReadUnknown) }
        received.append(next)
      }
      return received
    }
    try await send
    return result
  }

  func testPayloadFormats() async throws {
    let corpus = try editorSource()
    for link in [FileBenchmarkLink.standard, .fast] {
      try await measureFormats(corpus, link: link)
    }
  }

  private func measureFormats(_ corpus: Data, link: FileBenchmarkLink) async throws {
    let stream = try link.echoStream()
    defer { stream.end() }
    _ = try await Self.transfer(Data([0]), on: stream)  // Exclude Python startup.
    // A text file containing already-compressed data is a useful counterexample.
    let packed = try (corpus.prefix(1_000_000) as NSData).compressed(using: .zlib)
    let fixtures = [
      ("small", Data(corpus.prefix(16_000))), ("medium", Data(corpus.prefix(256_000))),
      ("large", corpus), ("encoded", (packed as Data).base64EncodedData()),
    ]
    for (kind, bytes) in fixtures {
      for algorithm: NSData.CompressionAlgorithm? in [nil, .lz4, .zlib] {
        for json in [true, false] {
          var samples = FileBenchmarkSamples()
          for _ in 0..<5 {
            let start = ContinuousClock.now
            let body =
              try algorithm.map { try (bytes as NSData).compressed(using: $0) as Data } ?? bytes
            let payload = json ? try JSONEncoder().encode(Body(content: body)) : body
            let encoded = ContinuousClock.now
            let received = try await Self.transfer(payload, on: stream)
            let delivered = ContinuousClock.now
            let decoded =
              json ? try JSONDecoder().decode(Body.self, from: received).content : received
            let result =
              try algorithm.map { try (decoded as NSData).decompressed(using: $0) as Data }
              ?? decoded
            let finish = ContinuousClock.now
            XCTAssertEqual(result, bytes)
            samples.add("wire_bytes", Double(payload.count))
            samples.add("encode_ms", (encoded - start) / .milliseconds(1))
            samples.add("link_ms", (delivered - encoded) / .milliseconds(1))
            samples.add("decode_ms", (finish - delivered) / .milliseconds(1))
            samples.add("total_ms", (finish - start) / .milliseconds(1))
          }
          let codec = algorithm == .lz4 ? "lz4" : algorithm == .zlib ? "zlib" : "raw"
          samples.report(
            "payload \(kind) \(bytes.count) \(codec) \(json ? "base64-json" : "binary") \(link.label)"
          )
        }
      }
    }
  }
}
