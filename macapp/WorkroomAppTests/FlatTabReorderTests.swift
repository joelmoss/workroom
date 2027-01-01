import XCTest

@testable import Workroom

/// Where a tab dragged along the title bar goes (#1005).
final class FlatTabReorderTests: XCTestCase {
  /// Under the buttons, a scrolled row's hidden tabs take no drop: the pointer counts as at the edge
  /// of what shows. Past an end of the row that shows, it is as it is.
  func testThePointerReachesNoTabScrolledOutOfSight() {
    let row = CGRect(x: 0, y: 0, width: 1000, height: 24)
    let middle = CGRect(x: 200, y: 0, width: 400, height: 24)
    XCTAssertEqual(FlatTabReorder.reach(300, along: row, visible: middle), 300)
    XCTAssertEqual(FlatTabReorder.reach(700, along: row, visible: middle), 600)
    XCTAssertEqual(FlatTabReorder.reach(50, along: row, visible: middle), 200)
    XCTAssertEqual(FlatTabReorder.reach(1200, along: row, visible: row), 1200)
    XCTAssertEqual(FlatTabReorder.reach(-40, along: row, visible: row), -40)
  }

  /// Four tabs, 100 wide and 10 apart: each other one is passed at its middle, from either side, and
  /// past the ends is the first or last place.
  func testATabPassesEachOtherAtItsMiddle() {
    func index(_ x: CGFloat, of dragged: Int) -> Int {
      FlatTabReorder.index(at: x, of: dragged, count: 4, width: 100, pitch: 110)
    }
    XCTAssertEqual(
      [10, 99, 159, 161, 269, 271, 381, 900].map { index($0, of: 0) },
      [
        0, 0, 0, 1, 1, 2, 3, 3,
      ])
    XCTAssertEqual(
      [900, 340, 271, 269, 161, 159, 49, -40].map { index($0, of: 3) },
      [
        3, 3, 3, 2, 2, 1, 0, 0,
      ])
  }

  /// The tabs between where it was and where it would go each close up by one place; no other moves.
  func testTheOthersOpenItsGap() {
    func offsets(_ dragged: Int, _ landing: Int) -> [CGFloat] {
      (0..<4).filter { $0 != dragged }.map {
        FlatTabReorder.offset(of: $0, dragged: dragged, landing: landing, pitch: 110)
      }
    }
    XCTAssertEqual(offsets(0, 2), [-110, -110, 0])
    XCTAssertEqual(offsets(3, 1), [0, 110, 110])
    XCTAssertEqual(offsets(1, 1), [0, 0, 0])
  }
}
