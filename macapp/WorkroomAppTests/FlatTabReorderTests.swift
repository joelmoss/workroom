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

  /// Workrooms side by side are in pane order in the bar, so any of them moves them all.
  func testAWorkroomSplitMovesWholeWhicheverIsDragged() throws {
    // A | B C D | E, the middle three in a workroom split.
    let split = splits(terminal: ["CD"], workroom: ["BCD"])
    for letter: Character in ["B", "C", "D"] {
      XCTAssertEqual(try dragged(letter, by: 40, in: "ABCDE", split), "ABCDE")
      XCTAssertEqual(try dragged(letter, by: 60, in: "ABCDE", split), "AEBCD")
      XCTAssertEqual(try dragged(letter, by: -60, in: "ABCDE", split), "BCDAE")
    }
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

  private func reorder(_ letter: Character, in bar: String, _ splits: FlatTabSplits) throws
    -> FlatTabReorder
  {
    try XCTUnwrap(
      FlatTabReorder(.tab(try XCTUnwrap(slots[letter])), in: row(bar), splits: splits))
  }

  /// The pointer, not the distance, says where a tab leaves for: among a group's tabs, before or
  /// after each by its halves, or beside the group near its ends.
  func testWhereATabLandsOutsideItsOwnGroup() throws {
    // A 0–100 | name 100–200, B –300, C –400, D –500 | E –600.
    let split = splits(group: "BCD")
    func landing(_ letter: Character, _ x: CGFloat) throws -> FlatTabReorder.Landing? {
      try reorder(letter, in: "ABCDE", split).landing(at: x, width: { _ in 100 }, spacing: 0)
    }
    XCTAssertEqual(try landing("A", 150), .join(group, before: slots["B"]))
    XCTAssertEqual(try landing("A", 240), .join(group, before: slots["B"]))
    XCTAssertEqual(try landing("A", 260), .join(group, before: slots["C"]))
    XCTAssertEqual(try landing("A", 480), .join(group, before: nil))
    for x: CGFloat in [50, 105, 495, 550, 900] {
      XCTAssertNil(try landing("A", x), "with no group, it only passes others: \(x)")
    }
    for x: CGFloat in [105, 350, 495] { XCTAssertNil(try landing("D", x), "its own: \(x)") }
    XCTAssertEqual(try landing("D", -40), .alone(index: 0, after: nil, before: slots["A"]))
    XCTAssertEqual(
      try landing("D", 520), .alone(index: 2, after: slots["C"], before: slots["E"]))
    XCTAssertEqual(try landing("D", 900), .alone(index: 3, after: slots["E"], before: nil))
  }

  /// Between two groups with nothing between them, and beside a run of workrooms side by side but
  /// never inside it. A group's only tab lands beside what is left once its group has gone.
  func testLandingBetweenGroupsAndBesideAWorkroomSplit() throws {
    let other = TargetID.terminalGroup(UUID())
    // [name A] [name B] | C, each name and tab 100 wide.
    var split = splits(group: "A")
    split.group[try XCTUnwrap(slots["B"])] = other
    let out = try reorder("A", in: "ABC", split)
    XCTAssertEqual(
      out.landing(at: 205, width: { _ in 100 }, spacing: 0),
      .alone(index: 1, after: nil, before: slots["B"]))
    XCTAssertEqual(
      out.landing(at: 330, width: { _ in 100 }, spacing: 0), .join(other, before: slots["B"]))
    // The same two side by side: C, from a group of its own, goes to the nearer end of the run.
    let third = TargetID.terminalGroup(UUID())
    split.group[try XCTUnwrap(slots["C"])] = third
    for slot in row("AB") { split.workroom[slot] = 0 }
    let beside = try reorder("C", in: "ABC", split)
    XCTAssertEqual(
      beside.landing(at: 195, width: { _ in 100 }, spacing: 0),
      .alone(index: 0, after: nil, before: slots["A"]))
    XCTAssertEqual(
      beside.landing(at: 205, width: { _ in 100 }, spacing: 0),
      .alone(index: 1, after: slots["B"], before: nil))
  }

  /// The others open a gap where it would land and close the one it left, and it goes into it when
  /// it is let go.
  func testThePreviewOfATabChangingGroups() throws {
    let split = splits(group: "BCD")
    let into = try reorder("A", in: "ABCDE", split)
    func offsets(_ preview: FlatTabReorder.Preview?, _ letters: String) -> [CGFloat?] {
      row(letters).map { preview?.offsets[.tab($0)] }
    }
    let join = FlatTabReorder.Landing.join(group, before: slots["C"])
    var preview = into.preview(
      of: join, landed: false, translation: 260, width: { _ in 100 }, spacing: 0)
    XCTAssertEqual(preview.map { letters($0.order) }, "BACDE")
    XCTAssertEqual(offsets(preview, "ABCDE"), [260, -100, 0, 0, 0])
    XCTAssertEqual(preview?.offsets[.group(group)], -100)
    XCTAssertEqual(preview?.resized, [group: 100])
    XCTAssertEqual(preview?.joining, group)
    preview = into.preview(
      of: join, landed: true, translation: 260, width: { _ in 100 }, spacing: 0)
    XCTAssertEqual(offsets(preview, "A"), [200], "in its gap")

    let out = try reorder("B", in: "ABCDE", split)
    preview = out.preview(
      of: .alone(index: 3, after: slots["E"], before: nil), landed: true, translation: 900,
      width: { _ in 100 }, spacing: 0)
    XCTAssertEqual(preview.map { letters($0.order) }, "ACDEB")
    XCTAssertEqual(offsets(preview, "ABCDE"), [0, 300, -100, -100, -100])
    XCTAssertEqual(preview?.resized, [group: -100])
    XCTAssertNil(preview?.joining)
  }

  /// A folded group takes a tab by the middle of its name, which stays put till it is let go.
  func testLandingOnAFoldedGroup() throws {
    // A 0–100 | name 100–200 | D –300.
    let reorder = try reorder("A", in: "ABCD", splits(group: "BC", folded: true))
    let join = FlatTabReorder.Landing.join(group, before: nil)
    XCTAssertEqual(reorder.landing(at: 150, width: { _ in 100 }, spacing: 0), join)
    XCTAssertNil(reorder.landing(at: 110, width: { _ in 100 }, spacing: 0))
    let d = FlatTabCell.tab(try XCTUnwrap(slots["D"]))
    for (landed, offset) in [(false, CGFloat(0)), (true, -100)] {
      let preview = reorder.preview(
        of: join, landed: landed, translation: 100, width: { _ in 100 }, spacing: 0)
      XCTAssertEqual(preview?.offsets[d], offset)
      XCTAssertEqual(preview?.offsets[.group(group)], offset)
    }
  }

  /// A group's tab moved among its own, as VoiceOver and the sidebar move it, stops at the edges of
  /// the group; nothing else lands inside.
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

  /// In a workroom split a group's name takes the whole split along; its tabs still move only within
  /// it, a terminal split among them whole.
  func testAGroupInsideAWorkroomSplit() throws {
    // A | [ name (B C) D | E ] F.
    let split = splits(terminal: ["BC"], workroom: ["BCDE"], group: "BCD")
    XCTAssertEqual(try dragged(.group(group), by: 60, in: "ABCDEF", split), "AFBCDE")
    XCTAssertEqual(try dragged("D", by: 900, in: "ABCDEF", split), "ABCDEF")
    XCTAssertEqual(try dragged("B", by: 60, in: "ABCDEF", split), "ADBCEF")
    XCTAssertEqual(try dragged("E", by: -900, in: "ABCDEF", split), "BCDEAF")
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
    XCTAssertEqual(try step("B", true, split), "ADBC")
    XCTAssertEqual(try step("C", false, split), "BCAD")
    XCTAssertEqual(try step("C", true, split), "ADBC")
    XCTAssertNil(try step("D", true, split))
  }
}
