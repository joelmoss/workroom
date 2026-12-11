import XCTest

@testable import WorkroomGit

final class TextDiffTests: XCTestCase {
  func testTwoTextsDiffAsOneFileTheParserReads() throws {
    let raw = try XCTUnwrap(
      TextDiff.unified(from: "one\ntwo\nthree\n", to: "one\n2\nthree\n", path: "notes.txt"))
    let diff = UnifiedDiff.parse(raw)
    let changed = diff.hunks.flatMap(\.lines).filter { $0.kind != .context }
    XCTAssertEqual(changed.map(\.text), ["two", "2"])
    XCTAssertEqual(changed.map(\.kind), [.deletion, .addition])
  }

  func testTheSameTextHasNoDiff() throws {
    let raw = try XCTUnwrap(TextDiff.unified(from: "same\n", to: "same\n", path: "a.txt"))
    XCTAssertTrue(UnifiedDiff.parse(raw).hunks.isEmpty)
  }
}
