import DaemonConnection
import DaemonConnectionTestSupport
import WorkroomDomain
import WorkroomVCS
import XCTest

final class DaemonFileWireTests: XCTestCase {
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
