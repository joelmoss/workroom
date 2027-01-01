import XCTest

@testable import TextEngine

/// Times the line storage's tree: inserting, building and iterating. Reported, not budgeted.
final class LineStoragePerformanceTests: XCTestCase {
  override func setUpWithError() throws {
    try XCTSkipUnless(
      isEnabled, "TEXT_ENGINE_PERF=1 in a release build: make app-bench-text-engine")
  }

  private func items(_ count: Int) -> [TextLineStorage<TextLine>.BuildItem] {
    (0..<count).map { .init(data: TextLine(), length: $0 + 1, height: 0.0) }
  }

  /// Random inserts into a tree already built.
  func testInsert() {
    let tree = TextLineStorage<TextLine>()
    tree.build(from: items(250_000), estimatedLineHeight: 1.0)
    measure {
      for _ in 0..<100_000 {
        tree.insert(
          line: TextLine(), atOffset: Int.random(in: 0..<tree.length), length: 1, height: 0.0)
      }
    }
  }

  func testBuild() {
    let tree = TextLineStorage<TextLine>()
    let lines = items(250_000)
    measure {
      tree.build(from: lines, estimatedLineHeight: 1.0)
    }
  }

  func testIterate() {
    let tree = TextLineStorage<TextLine>()
    tree.build(from: items(100_000), estimatedLineHeight: 1.0)
    var lines = 0
    measure {
      for _ in tree { lines += 1 }
    }
    XCTAssertEqual(lines % 100_000, 0)
    XCTAssertGreaterThan(lines, 0)
  }
}
