import WorkroomDomain
import XCTest

@testable import Workroom

/// How a flat tab, or a terminal group, moves along the title bar (#1005) without breaking a split
/// or a group. Letters are tabs, each 100 wide with none between them, as a group's name is.
final class FlatTabReorderTests: XCTestCase {
  private var slots: [Character: FlatTabSlot] = [:]

  override func setUp() {
    for letter in "ABCDEFGH" { slots[letter] = .tab(UUID()) }
  }

  private func row(_ letters: String) -> [FlatTabSlot] { letters.compactMap { slots[$0] } }

  private func letters(_ row: [FlatTabSlot]) -> String {
    String(row.compactMap { slot in slots.first { $0.value == slot }?.key })
  }

  private let group = TargetID.terminalGroup(UUID())

  private func splits(
    terminal: [String] = [], workroom: [String] = [], group grouped: String = "",
    folded: Bool = false
  ) -> FlatTabSplits {
    func numbered(_ groups: [String]) -> [FlatTabSlot: Int] {
      var split: [FlatTabSlot: Int] = [:]
      for (index, group) in groups.enumerated() {
        for slot in row(group) { split[slot] = index }
      }
      return split
    }
    return FlatTabSplits(
      terminal: numbered(terminal), workroom: numbered(workroom),
      group: Dictionary(uniqueKeysWithValues: row(grouped).map { ($0, group) }),
      folded: folded ? [group] : [])
  }

  private func dragged(
    _ letter: Character, by distance: CGFloat, in bar: String, _ splits: FlatTabSplits
  ) throws -> String {
    try dragged(.tab(try XCTUnwrap(slots[letter])), by: distance, in: bar, splits)
  }

  private func dragged(
    _ cell: FlatTabCell, by distance: CGFloat, in bar: String, _ splits: FlatTabSplits
  ) throws -> String {
    let reorder = try XCTUnwrap(FlatTabReorder(cell, in: row(bar), splits: splits))
    return letters(reorder.preview(translation: distance, width: { _ in 100 }, spacing: 0).order)
  }

  func testATabDraggedAlongTheBarPassesOthersAtTheirMiddles() throws {
    XCTAssertEqual(try dragged("A", by: 40, in: "ABC", splits()), "ABC")
    XCTAssertEqual(try dragged("A", by: 60, in: "ABC", splits()), "BAC")
    XCTAssertEqual(try dragged("C", by: -900, in: "ABC", splits()), "CAB")
  }

  func testATerminalSplitMovesWholeAndNothingLandsInside() throws {
    let split = splits(terminal: ["BC"])
    XCTAssertEqual(try dragged("C", by: 60, in: "ABCD", split), "ADBC")
    XCTAssertEqual(try dragged("B", by: -60, in: "ABCD", split), "BCAD")
    // The split is passed at its own middle, 100 along.
    XCTAssertEqual(try dragged("A", by: 90, in: "ABCD", split), "ABCD")
    XCTAssertEqual(try dragged("A", by: 110, in: "ABCD", split), "BCAD")
  }

  func testATabMovesWithinItsBracketAndPastItsEdgeTakesTheBracket() throws {
    // A | B C D | E, the middle three in a workroom split.
    let split = splits(workroom: ["BCD"])
    XCTAssertEqual(try dragged("B", by: 60, in: "ABCDE", split), "ACBDE")
    XCTAssertEqual(try dragged("B", by: 160, in: "ABCDE", split), "ACDBE")
    // At the edge, 200 along, and up to halfway past E, it is still the tab that moves.
    XCTAssertEqual(try dragged("B", by: 240, in: "ABCDE", split), "ACDBE")
    // Past E's middle, the whole bracket goes, in its own order.
    XCTAssertEqual(try dragged("B", by: 260, in: "ABCDE", split), "AEBCD")
    XCTAssertEqual(try dragged("D", by: -260, in: "ABCDE", split), "BCDAE")
  }

  func testATerminalSplitInsideABracketStaysWhole() throws {
    let split = splits(terminal: ["CD"], workroom: ["BCD"])
    XCTAssertEqual(try dragged("B", by: 110, in: "ABCDE", split), "ACDBE")
    XCTAssertEqual(try dragged("D", by: -60, in: "ABCDE", split), "ACDBE")
    XCTAssertEqual(try dragged("D", by: 60, in: "ABCDE", split), "AEBCD")
  }

  /// The tabs dragged together follow the pointer, held within the bar; the rest open the gap.
  func testThePreviewDrawsEachTabWhereTheOrderPutsIt() throws {
    let split = splits(terminal: ["AB"])
    let reorder = try XCTUnwrap(
      FlatTabReorder(.tab(try XCTUnwrap(slots["A"])), in: row("ABC"), splits: split))
    let preview = reorder.preview(translation: 900, width: { _ in 100 }, spacing: 4)
    XCTAssertEqual(letters(preview.order), "CAB")
    XCTAssertEqual(row("ABC").map { preview.offsets[.tab($0)] }, [104, 104, -208])
  }

  /// A group's tab moves among its own and stops at the edges of the group, however far it is
  /// dragged; nothing else lands inside.
  func testAGroupsTabStaysInItsGroup() throws {
    // A | name B C D | E, the name 100 wide too.
    let split = splits(group: "BCD")
    XCTAssertEqual(try dragged("B", by: 60, in: "ABCDE", split), "ACBDE")
    XCTAssertEqual(try dragged("B", by: 900, in: "ABCDE", split), "ACDBE")
    XCTAssertEqual(try dragged("D", by: -900, in: "ABCDE", split), "ADBCE")
    // The group is passed whole, at its own middle, 200 along.
    XCTAssertEqual(try dragged("A", by: 190, in: "ABCDE", split), "ABCDE")
    XCTAssertEqual(try dragged("A", by: 210, in: "ABCDE", split), "BCDAE")

    let reorder = try XCTUnwrap(
      FlatTabReorder(.tab(try XCTUnwrap(slots["D"])), in: row("ABCDE"), splits: split))
    let preview = reorder.preview(translation: -900, width: { _ in 100 }, spacing: 4)
    XCTAssertEqual(preview.offsets[.tab(try XCTUnwrap(slots["D"]))], -208, "beside the name")
    XCTAssertEqual(preview.offsets[.group(group)], 0)
    XCTAssertNil(reorder.order(steppingForward: true), "the group's end")
    XCTAssertEqual(reorder.order(steppingForward: false).map(letters), "ABDCE")
    XCTAssertEqual(letters(reorder.order(toIndex: 0, of: try XCTUnwrap(slots["D"]))), "ADBCE")
  }

  /// A group dragged by its name takes its tabs, folded or not, and a folded one is as wide as its
  /// name to what passes it.
  func testAGroupMovesWholeByItsName() throws {
    for folded in [false, true] {
      let split = splits(group: "BC", folded: folded)
      XCTAssertEqual(try dragged(.group(group), by: 60, in: "ABCDE", split), "ADBCE")
      XCTAssertEqual(try dragged(.group(group), by: -60, in: "ABCDE", split), "BCADE")
      let reorder = try XCTUnwrap(FlatTabReorder(.group(group), in: row("ABCDE"), splits: split))
      XCTAssertEqual(reorder.order(steppingForward: true).map(letters), "ADBCE")
      let preview = reorder.preview(translation: 60, width: { _ in 100 }, spacing: 0)
      XCTAssertEqual(preview.offsets[.group(group)], 60)
      XCTAssertEqual(preview.offsets[.tab(try XCTUnwrap(slots["B"]))], folded ? nil : 60)
      XCTAssertEqual(
        preview.offsets[.tab(try XCTUnwrap(slots["D"]))], folded ? -100 : -300)
    }
    XCTAssertEqual(try dragged("A", by: 60, in: "ABCD", splits(group: "BC", folded: true)), "BCAD")
  }

  /// In a workroom split a group moves within the bracket by its name, and past the edge takes it;
  /// its tabs still go nowhere, and a terminal split inside it stays whole.
  func testAGroupInsideABracket() throws {
    // A | [ name (B C) D | E ] F.
    let split = splits(terminal: ["BC"], workroom: ["BCDE"], group: "BCD")
    XCTAssertEqual(try dragged(.group(group), by: 60, in: "ABCDEF", split), "AEBCDF")
    XCTAssertEqual(try dragged(.group(group), by: 160, in: "ABCDEF", split), "AFBCDE")
    XCTAssertEqual(try dragged("D", by: 900, in: "ABCDEF", split), "ABCDEF")
    XCTAssertEqual(try dragged("B", by: 60, in: "ABCDEF", split), "ADBCEF")
    XCTAssertEqual(try dragged("E", by: -900, in: "ABCDEF", split), "BCDEAF")
    XCTAssertEqual(try dragged("E", by: -210, in: "ABCDEF", split), "AEBCDF")
  }

  func testAnIndexInsideASplitLandsBesideIt() throws {
    func moved(_ letter: Character, to index: Int, _ splits: FlatTabSplits) throws -> String {
      let slot = try XCTUnwrap(slots[letter])
      let reorder = try XCTUnwrap(FlatTabReorder(.tab(slot), in: row("ABCDE"), splits: splits))
      return letters(reorder.order(toIndex: index, of: slot))
    }
    let terminal = splits(terminal: ["BC"])
    XCTAssertEqual(try moved("A", to: 1, terminal), "BCADE")
    XCTAssertEqual(try moved("D", to: 2, terminal), "ADBCE")
    XCTAssertEqual(try moved("E", to: 0, terminal), "EABCD")
    let workroom = splits(workroom: ["BCD"])
    XCTAssertEqual(try moved("B", to: 3, workroom), "ACDBE")
    XCTAssertEqual(try moved("B", to: 4, workroom), "AEBCD")
    XCTAssertEqual(try moved("D", to: 0, workroom), "BCDAE")
    XCTAssertEqual(try moved("A", to: 2, workroom), "BCDAE")
  }

  func testSteppingGoesOnePlaceAndStopsAtTheEnds() throws {
    func step(_ letter: Character, _ forward: Bool, _ splits: FlatTabSplits) throws -> String? {
      let reorder = FlatTabReorder(
        .tab(try XCTUnwrap(slots[letter])), in: row("ABCD"), splits: splits)
      return try XCTUnwrap(reorder).order(steppingForward: forward).map(letters)
    }
    let split = splits(workroom: ["BC"])
    XCTAssertNil(try step("A", false, split))
    XCTAssertEqual(try step("A", true, split), "BCAD")
    XCTAssertEqual(try step("B", true, split), "ACBD")
    XCTAssertEqual(try step("C", true, split), "ADBC")
    XCTAssertNil(try step("D", true, split))
  }
}
