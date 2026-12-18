import XCTest

@testable import WorkroomWire

final class SessionFrameTests: XCTestCase {
  func testRejectsUnknownKind() {
    var decoder = SessionFrameDecoder()
    decoder.push([0xFF, 0, 0, 0, 0])
    XCTAssertThrowsError(try decoder.next()) { error in
      XCTAssertEqual(error as? SessionProtocolError, .unknownFrameKind(0xFF))
    }
    XCTAssertThrowsError(try decoder.next()) { error in
      XCTAssertEqual(error as? SessionProtocolError, .decoderFailed)
    }
  }

  func testRejectsOversizedFrame() {
    var decoder = SessionFrameDecoder()
    decoder.push([SessionFrameKind.output.rawValue, 0x00, 0x20, 0x00, 0x00])
    XCTAssertThrowsError(try decoder.next()) { error in
      XCTAssertEqual(error as? SessionProtocolError, .frameTooLarge(0x20_0000))
    }
  }

  func testIdentifierUUIDRoundTrip() {
    let uuid = UUID()
    let identifier = SessionIdentifier(uuid)
    XCTAssertEqual(identifier.uuidString.lowercased(), uuid.uuidString.lowercased())
    XCTAssertEqual(SessionIdentifier(uuidString: identifier.uuidString)?.bytes, identifier.bytes)
  }

  func testBoundedListDecodeRejectsHugeCount() {
    var writer = SessionByteWriter()
    writer.writeUInt32(1_000_000)
    XCTAssertThrowsError(try SessionDescriptor.decodeList(writer.bytes))
  }
}
