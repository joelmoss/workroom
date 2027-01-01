import WorkroomDomain
import XCTest

@testable import Workroom

/// How a flat tab, or a terminal group, moves along the title bar (#1005) without breaking a split
/// or a group. Letters are tabs, each 100 wide with none between them.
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
    standalone: String = ""
  ) -> FlatTabSplits {
    let alone = TargetID.standalone(UUID())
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
      standalone: Dictionary(uniqueKeysWithValues: row(standalone).map { ($0, alone) }))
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

  /// A standalone terminal and a file opened beside it are one target's, which the bar keeps
  /// together, so they move as one and nothing lands between them.
  func testAStandaloneTerminalAndItsFileMoveAsOne() throws {
    let split = splits(standalone: "BC")
    XCTAssertEqual(try dragged("C", by: 60, in: "ABCD", split), "ADBC")
    XCTAssertEqual(try dragged("B", by: -60, in: "ABCD", split), "BCAD")
    XCTAssertEqual(try dragged("A", by: 90, in: "ABCD", split), "ABCD")
    XCTAssertEqual(
      try reorder("B", in: "ABCD", split).order(steppingForward: true).map(letters), "ADBC")
    XCTAssertNil(try reorder("C", in: "ABC", split).order(steppingForward: true))

    // A 0–100 | B –200, C –300 | D –400.
    let a = try reorder("A", in: "ABCD", split)
    XCTAssertEqual(landing(a, 150), .init(index: 0, after: nil, before: slots["B"]))
    XCTAssertEqual(landing(a, 205), .init(index: 1, after: slots["C"], before: slots["D"]))
    XCTAssertEqual(landing(a, 250), .init(index: 1, after: slots["C"], before: slots["D"]))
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

  /// Where `reorder` lands at `x`, every cell 100 wide.
  private func landing(
    _ reorder: FlatTabReorder, _ x: CGFloat, leavesGroup: Bool = true
  ) -> FlatTabReorder.Landing? {
    reorder.landing(at: x, width: { _ in 100 }, spacing: 0, leavesGroup: leavesGroup)
  }

  private func preview(
    _ reorder: FlatTabReorder, _ landing: FlatTabReorder.Landing, landed: Bool = false,
    by distance: CGFloat = 0
  ) -> FlatTabReorder.Preview? {
    reorder.preview(
      of: landing, landed: landed, translation: distance, width: { _ in 100 }, spacing: 0)
  }

  /// The pointer, not the distance, says where a tab goes: past another tab, or all of another
  /// group's, at its middle, and never onto or in among them. A file's tab stays in its group.
  func testWhereATabLandsOutsideItsOwnGroup() throws {
    // A 0–100 | B –200, C –300, D –400 | E –500.
    let split = splits(group: "BCD")
    let a = try reorder("A", in: "ABCDE", split)
    let first = FlatTabReorder.Landing(index: 0, after: nil, before: slots["B"])
    for x: CGFloat in [50, 105, 150, 240] { XCTAssertEqual(landing(a, x), first, "\(x)") }
    let second = FlatTabReorder.Landing(index: 1, after: slots["D"], before: slots["E"])
    for x: CGFloat in [260, 350, 395, 440] { XCTAssertEqual(landing(a, x), second, "\(x)") }
    XCTAssertEqual(landing(a, 460), .init(index: 2, after: slots["E"], before: nil))

    let d = try reorder("D", in: "ABCDE", split)
    for x: CGFloat in [105, 250, 395] { XCTAssertNil(landing(d, x), "its own: \(x)") }
    XCTAssertEqual(landing(d, -40), .init(index: 0, after: nil, before: slots["A"]))
    XCTAssertEqual(landing(d, 420), .init(index: 2, after: slots["C"], before: slots["E"]))
    XCTAssertEqual(landing(d, 900), .init(index: 3, after: slots["E"], before: nil))
    for x: CGFloat in [50, 450, 900] { XCTAssertNil(landing(d, x, leavesGroup: false), "\(x)") }
  }

  /// Between two groups with nothing between them, and beside a run of workrooms side by side but
  /// never inside it. A group's only tab lands beside what is left once its group has gone.
  func testLandingBetweenGroupsAndBesideAWorkroomSplit() throws {
    let other = TargetID.terminalGroup(UUID())
    // [A] [B] | C.
    var split = splits(group: "A")
    split.group[try XCTUnwrap(slots["B"])] = other
    let out = try reorder("A", in: "ABC", split)
    XCTAssertEqual(landing(out, 130), .init(index: 1, after: nil, before: slots["B"]))
    XCTAssertEqual(landing(out, 160), .init(index: 2, after: slots["B"], before: slots["C"]))
    // The same two side by side: C, from a group of its own, goes to the nearer end of the run.
    split.group[try XCTUnwrap(slots["C"])] = .terminalGroup(UUID())
    for slot in row("AB") { split.workroom[slot] = 0 }
    let beside = try reorder("C", in: "ABC", split)
    XCTAssertEqual(landing(beside, 95), .init(index: 0, after: nil, before: slots["A"]))
    XCTAssertEqual(landing(beside, 105), .init(index: 1, after: slots["B"], before: nil))
    // Dragged whole, one of them takes the other along, by the distance.
    let run = try XCTUnwrap(FlatTabReorder(.group(group), in: row("ABC"), splits: split))
    XCTAssertNil(landing(run, 900))
  }

  /// The others open a gap where it would land and close the one it left, and it goes into it when
  /// it is let go.
  func testThePreviewOfATabLeavingItsGroup() throws {
    let split = splits(group: "BCD")
    func offsets(_ preview: FlatTabReorder.Preview?, _ letters: String) -> [CGFloat?] {
      row(letters).map { preview?.offsets[.tab($0)] }
    }
    let out = try reorder("B", in: "ABCDE", split)
    let end = FlatTabReorder.Landing(index: 3, after: slots["E"], before: nil)
    XCTAssertEqual(offsets(preview(out, end, by: 380), "ABCDE"), [0, 380, -100, -100, -100])
    let left = preview(out, end, landed: true, by: 900)
    XCTAssertEqual(left.map { letters($0.order) }, "ACDEB")
    XCTAssertEqual(offsets(left, "ABCDE"), [0, 300, -100, -100, -100])
    // E has closed under a drag held still past it: that place is gone.
    XCTAssertNil(preview(try reorder("B", in: "ABCD", split), end, by: 900))
  }

  /// A target's only tab moves the target, so a drag past others' never moves its terminal among
  /// them; one of several, or a tab with no group, moves alone.
  func testAGroupsOnlyTabMovesTheGroup() throws {
    let a = try XCTUnwrap(slots["A"])
    let b = try XCTUnwrap(slots["B"])
    XCTAssertEqual(splits(group: "A").moved(by: a), .group(group))
    XCTAssertEqual(splits(group: "A").moved(by: b), .tab(b))
    XCTAssertEqual(splits(group: "AB").moved(by: a), .tab(a))
  }

  /// A group passes another at its middle, and never joins it.
  func testAGroupPassesAnother() throws {
    // A B 0–200 | other C –300 | D –400.
    let other = TargetID.terminalGroup(UUID())
    var split = splits(group: "AB")
    split.group[try XCTUnwrap(slots["C"])] = other
    let reorder = try XCTUnwrap(FlatTabReorder(.group(group), in: row("ABCD"), splits: split))
    XCTAssertEqual(landing(reorder, 240), .init(index: 0, after: nil, before: slots["C"]))
    let past = FlatTabReorder.Landing(index: 1, after: slots["C"], before: slots["D"])
    XCTAssertEqual(landing(reorder, 260), past)
    XCTAssertEqual(landing(reorder, 340), past)

    let over = preview(reorder, past, by: 150)
    XCTAssertEqual(over.map { letters($0.order) }, "CABD")
    XCTAssertEqual(row("ABCD").map { over?.offsets[.tab($0)] }, [150, 150, -200, 0])
  }

  /// A group's tab moved among its own, as VoiceOver and the sidebar move it, stops at the edges of
  /// the group; nothing else lands inside.
  func testAGroupsTabStaysInItsGroup() throws {
    // A | B C D | E.
    let split = splits(group: "BCD")
    XCTAssertEqual(try dragged("B", by: 60, in: "ABCDE", split), "ACBDE")
    XCTAssertEqual(try dragged("B", by: 900, in: "ABCDE", split), "ACDBE")
    XCTAssertEqual(try dragged("D", by: -900, in: "ABCDE", split), "ADBCE")
    // The group is passed whole, at its own middle, 150 along.
    XCTAssertEqual(try dragged("A", by: 140, in: "ABCDE", split), "ABCDE")
    XCTAssertEqual(try dragged("A", by: 160, in: "ABCDE", split), "BCDAE")

    let reorder = try XCTUnwrap(
      FlatTabReorder(.tab(try XCTUnwrap(slots["D"])), in: row("ABCDE"), splits: split))
    let preview = reorder.preview(translation: -900, width: { _ in 100 }, spacing: 4)
    XCTAssertEqual(preview.offsets[.tab(try XCTUnwrap(slots["D"]))], -208, "the group's start")
    XCTAssertEqual(preview.offsets[.group(group)], 0)
    XCTAssertNil(reorder.order(steppingForward: true), "the group's end")
    XCTAssertEqual(reorder.order(steppingForward: false).map(letters), "ABDCE")
    XCTAssertEqual(letters(reorder.order(toIndex: 0, of: try XCTUnwrap(slots["D"]))), "ADBCE")
  }

  /// A group moved whole takes its tabs.
  func testAGroupMovesWhole() throws {
    let split = splits(group: "BC")
    XCTAssertEqual(try dragged(.group(group), by: 60, in: "ABCDE", split), "ADBCE")
    XCTAssertEqual(try dragged(.group(group), by: -60, in: "ABCDE", split), "BCADE")
    let reorder = try XCTUnwrap(FlatTabReorder(.group(group), in: row("ABCDE"), splits: split))
    XCTAssertEqual(reorder.order(steppingForward: true).map(letters), "ADBCE")
    let preview = reorder.preview(translation: 60, width: { _ in 100 }, spacing: 0)
    XCTAssertEqual(preview.offsets[.group(group)], 60)
    XCTAssertEqual(preview.offsets[.tab(try XCTUnwrap(slots["B"]))], 60)
    XCTAssertEqual(preview.offsets[.tab(try XCTUnwrap(slots["D"]))], -200)
  }

  /// In a workroom split a group moved whole takes the whole split along; its tabs still move only
  /// within it, a terminal split among them whole.
  func testAGroupInsideAWorkroomSplit() throws {
    // A | [ (B C) D | E ] F.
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
