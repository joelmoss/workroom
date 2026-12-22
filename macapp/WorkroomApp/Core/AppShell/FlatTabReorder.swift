import CoreGraphics

/// Which splits a window's flat tabs are in (#1005), each split numbered apart from the others.
struct FlatTabSplits: Equatable {
  /// Tabs split together within their workroom.
  var terminal: [FlatTabSlot: Int] = [:]
  /// Tabs of the workrooms shown side by side: every tab of each, whether or not it is on screen.
  var workroom: [FlatTabSlot: Int] = [:]

  /// What VoiceOver adds to `slot`'s name, since the brackets around a split are only drawn.
  func spoken(_ slot: FlatTabSlot) -> String? {
    var parts: [String] = []
    if let split = terminal[slot] {
      parts.append("in a split of \(terminal.values.filter { $0 == split }.count) tabs")
    }
    if workroom[slot] != nil { parts.append("in a workroom split") }
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
  }
}

/// How one flat tab moves along the title bar (#1005). The bar's drag, its preview, VoiceOver's
/// moves and the sidebar's drag all ask this, so none of them can break a split:
///
/// - A tab in a terminal split takes the split with it, in pane order.
/// - A tab of a workroom split moves within its bracket; taken past the bracket's edge, it moves the
///   whole bracket, whose own order stays.
/// - No other tab lands inside either kind of split.
struct FlatTabReorder {
  /// The bar in the pieces that move whole: a workroom split's tabs, a terminal split's, or a tab.
  private let blocks: [[FlatTabSlot]]
  /// Which of `blocks` holds the moving tab.
  private let block: Int
  /// That block's own pieces, when it is a workroom split: a terminal split's tabs, or a tab.
  private let units: [[FlatTabSlot]]
  /// Which of `units` holds the moving tab.
  private let unit: Int
  /// The tabs that move under the pointer: the moving tab, and those split with it.
  let moving: [FlatTabSlot]

  init?(_ slot: FlatTabSlot, in slots: [FlatTabSlot], splits: FlatTabSplits) {
    let blocks = Self.runs(slots) { slot in
      splits.workroom[slot].map { .workroom($0) } ?? splits.terminal[slot].map { .terminal($0) }
    }
    guard let block = blocks.firstIndex(where: { $0.contains(slot) }) else { return nil }
    let units = Self.runs(blocks[block]) { splits.terminal[$0].map { .terminal($0) } }
    guard let unit = units.firstIndex(where: { $0.contains(slot) }) else { return nil }
    self.blocks = blocks
    self.block = block
    self.units = units
    self.unit = unit
    moving = units[unit]
  }

  private enum Split: Equatable {
    case terminal(Int)
    case workroom(Int)
  }

  /// `slots` cut into runs of one split, a tab in none being a run of its own.
  private static func runs(_ slots: [FlatTabSlot], by split: (FlatTabSlot) -> Split?)
    -> [[FlatTabSlot]]
  {
    var runs: [[FlatTabSlot]] = []
    var last: Split?
    for slot in slots {
      let own = split(slot)
      if own != nil, own == last {
        runs[runs.count - 1].append(slot)
      } else {
        runs.append([slot])
      }
      last = own
    }
    return runs
  }

  // MARK: Moves

  private func order(movingUnitTo index: Int) -> [FlatTabSlot] {
    var units = units
    units.insert(units.remove(at: unit), at: index)
    var blocks = blocks
    blocks[block] = units.flatMap { $0 }
    return blocks.flatMap { $0 }
  }

  private func order(movingBlockTo index: Int) -> [FlatTabSlot] {
    var blocks = blocks
    blocks.insert(blocks.remove(at: block), at: index)
    return blocks.flatMap { $0 }
  }

  /// One place on, or back: past the next piece of its bracket, or, at the bracket's edge, the
  /// bracket past what is beside it. Nil at the end of the bar.
  func order(steppingForward forward: Bool) -> [FlatTabSlot]? {
    let step = forward ? 1 : -1
    if units.indices.contains(unit + step) { return order(movingUnitTo: unit + step) }
    if blocks.indices.contains(block + step) { return order(movingBlockTo: block + step) }
    return nil
  }

  /// With the tab at `index` among the bar's tabs, as near as its splits allow.
  func order(toIndex index: Int, of slot: FlatTabSlot) -> [FlatTabSlot] {
    let shown = blocks.flatMap { $0 }
    let from = shown.firstIndex(of: slot) ?? 0
    // Where each tab that isn't `slot` is once it is lifted out.
    let rest = shown.filter { $0 != slot }
    let place = Dictionary(uniqueKeysWithValues: rest.enumerated().map { ($1, $0) })
    // How many of `pieces` are before the gap. One it falls inside is passed, going the way it moved.
    func passed(_ pieces: [[FlatTabSlot]]) -> Int {
      pieces.filter { piece in
        let places = piece.compactMap { place[$0] }
        guard let first = places.first, let last = places.last else { return false }
        return index > from ? first < index : last < index
      }.count
    }
    if units.count > 1 {
      let mates = blocks[block].compactMap { place[$0] }
      if let first = mates.first, let last = mates.last, (first...last + 1).contains(index) {
        return order(movingUnitTo: passed(units.enumerated().filter { $0.offset != unit }.map(\.1)))
      }
    }
    return order(movingBlockTo: passed(blocks.enumerated().filter { $0.offset != block }.map(\.1)))
  }

  // MARK: The drag

  /// A drag's preview: the order the bar would take, and how far each tab is drawn from its place.
  struct Preview {
    let order: [FlatTabSlot]
    let offsets: [FlatTabSlot: CGFloat]
  }

  /// The tab dragged `translation` along the bar. Its own split follows the pointer, kept within the
  /// tabs; the others stand where the order it makes puts them.
  func preview(
    translation: CGFloat, width: (FlatTabSlot) -> CGFloat, spacing: CGFloat
  ) -> Preview {
    func size(_ run: [FlatTabSlot]) -> CGFloat {
      TabStripOverflow.runWidth(run.map(width), spacing: spacing)
    }
    func start(of index: Int, in runs: [[FlatTabSlot]]) -> CGFloat {
      runs[..<index].reduce(0) { $0 + size($1) + spacing }
    }
    let blockStart = start(of: block, in: blocks)
    let blockWidth = size(blocks[block])
    let unitStart = blockStart + start(of: unit, in: units)
    let unitWidth = size(moving)
    let end = size(blocks.flatMap { $0 })
    let moved = min(max(translation, -unitStart), max(-unitStart, end - unitStart - unitWidth))

    // How far it is past its bracket's edge, which is how far it has taken the bracket.
    let leading = unitStart - blockStart
    let trailing = blockWidth - leading - unitWidth
    let past = moved > trailing ? moved - trailing : min(0, moved + leading)
    let blockTo = TabReorder.dropTargetIndex(
      widths: blocks.map(size), draggedIndex: block, translation: past, spacing: spacing)
    let order =
      if blockTo != block {
        order(movingBlockTo: blockTo)
      } else {
        order(
          movingUnitTo: TabReorder.dropTargetIndex(
            widths: units.map(size), draggedIndex: unit, translation: moved, spacing: spacing))
      }

    var offsets: [FlatTabSlot: CGFloat] = [:]
    var x: CGFloat = 0
    for slot in blocks.flatMap({ $0 }) {
      offsets[slot] = -x
      x += width(slot) + spacing
    }
    x = 0
    for slot in order {
      offsets[slot, default: 0] += x
      x += width(slot) + spacing
    }
    for slot in moving { offsets[slot] = moved }
    return Preview(order: order, offsets: offsets)
  }
}
