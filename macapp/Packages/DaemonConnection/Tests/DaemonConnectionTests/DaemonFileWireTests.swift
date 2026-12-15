import DaemonConnection
import DaemonConnectionTestSupport
import WorkroomDomain
import WorkroomVCS
import XCTest

final class DaemonFileWireTests: XCTestCase {
  func testOnlySupportedRemoteReplacementsUseTheSavedBytes() async throws {
    let base = Data(repeating: 65, count: 256_000)
    let hash = FileContents.sha256(of: base)
    var target = base
    target[123] = 66
    let cases: [(HostID, Int, String?, Data, String)] = [
      (.remote(UUID()), 8, hash, target, "delta"),
      (.remote(UUID()), 8, hash, base + Data(repeating: 65, count: 16_384), "lz4"),
      (.remote(UUID()), 7, hash, target, "lz4"),
      (.local, 8, hash, target, "raw"),
      (.remote(UUID()), 8, String(repeating: "0", count: 64), target, "lz4"),
      (.remote(UUID()), 8, nil, target, "lz4"),
    ]
    for (host, version, guardHash, target, payload) in cases {
      let fake = try FakeDaemon(
        version: DaemonHandshake.minFileVersion,
        fileReplying: { _ in
          #"{"version":\#(version),"result":{"version":\#(version),"#
            + #""max_read_bytes":8388608,"max_subscriptions":64}}"#
        })
      defer { fake.stop() }
      let connection = try await DaemonClient.connect(host: host, socketPath: fake.socketPath)
      let request = DaemonFileRequest(
        method: "write", root: "/", path: "a", expectedSha256: guardHash,
        expectAbsent: guardHash == nil ? true : nil)
      _ = try await connection.fileRequest(request, writeContent: target) {
        XCTAssertTrue(version >= 8 && host != .local && guardHash != nil)
        return base
      }
      let sent = try XCTUnwrap(fake.receivedFileRequests.last)
      let json = try JSONSerialization.jsonObject(with: Data(sent.utf8.prefix { $0 != 0 }))
      let header = try XCTUnwrap(json as? [String: Any])
      XCTAssertEqual(header["payload"] as? String, payload)
      XCTAssertEqual(header["payload_size"] as? Int, target.count)
      XCTAssertEqual(header["payload_sha256"] as? String, FileContents.sha256(of: target))
      await connection.close()
    }
  }

  func testOnlyLargeRemoteWritesUseCompression() async throws {
    for host in [HostID.local, .remote(UUID())] {
      let fake = try FakeDaemon(
        version: DaemonHandshake.minFileVersion,
        fileReplying: { _ in
          #"{"version":7,"result":{"version":7,"max_read_bytes":8388608,"max_subscriptions":64}}"#
        })
      defer { fake.stop() }
      let connection = try await DaemonClient.connect(host: host, socketPath: fake.socketPath)
      XCTAssertEqual(connection.fileVersion, 7)
      for count in [0, 65_535, 65_536] {
        let bytes = Data(repeating: 65, count: count)
        let request = DaemonFileRequest(method: "write", root: "/", path: "a", expectAbsent: true)
        _ = try await connection.fileRequest(request, writeContent: bytes)
        // FakeDaemon records UTF-8 strings. Only the header is guaranteed to be text.
        let sent = try XCTUnwrap(fake.receivedFileRequests.last).utf8
        let end = try XCTUnwrap(sent.firstIndex(of: 0), "even an empty save has a separator")
        let json = try JSONSerialization.jsonObject(with: Data(sent[..<end]))
        let header = try XCTUnwrap(json as? [String: Any])
        let compressed = host != .local && count == 65_536
        XCTAssertEqual(header["payload"] as? String, compressed ? "lz4" : "raw")
        XCTAssertEqual(header["payload_size"] as? Int, count)
        XCTAssertEqual(header["payload_sha256"] as? String, FileContents.sha256(of: bytes))
        XCTAssertNil(header["content"])
      }
      await connection.close()
    }
  }
}
