import CoreGraphics

/// Which of a window's flat tabs are split together (#1005), each split numbered apart from the
/// others. Only for VoiceOver, since only the panes show a split: it holds no tab to another.
struct FlatTabSplits: Equatable {
  /// Tabs split together within their workroom.
  var terminal: [FlatTabSlot: Int] = [:]
  /// Tabs of the workrooms shown side by side: every tab of each, whether or not it is on screen.
  var workroom: [FlatTabSlot: Int] = [:]

  /// What VoiceOver adds to `slot`'s name.
  func spoken(_ slot: FlatTabSlot) -> String? {
    var parts: [String] = []
    if let split = terminal[slot] {
      parts.append("in a split of \(terminal.values.filter { $0 == split }.count) tabs")
    }
    if workroom[slot] != nil { parts.append("in a workroom split") }
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
  }
}

/// Where a tab dragged along the title bar's row of flat tabs goes (#1005): anywhere in it, past each
/// other tab at its middle. Every tab is as wide, and `pitch` is from one's start to the next's.
enum FlatTabReorder {
  /// `x` along the bar's row, which is `row`, held at the edge of what shows of it (`visible`) on a
  /// side where more is scrolled out of sight. Past an end that shows, it is as it is.
  static func reach(_ x: CGFloat, along row: CGRect, visible: CGRect) -> CGFloat {
    let from = visible.minX > row.minX + 1 ? visible.minX : -.infinity
    let to = visible.maxX < row.maxX - 1 ? visible.maxX : .infinity
    return min(max(x, from), max(from, to))
  }

  /// The index the tab at `dragged` of `count` takes with the pointer at `x` along the row as it is
  /// without the drag.
  static func index(
    at x: CGFloat, of dragged: Int, count: Int, width: CGFloat, pitch: CGFloat
  ) -> Int {
    (0..<count).filter { $0 != dragged && CGFloat($0) * pitch + width / 2 < x }.count
  }

  /// How far the tab at `index` stands from its place while the one at `dragged` is over `landing`.
  static func offset(of index: Int, dragged: Int, landing: Int, pitch: CGFloat) -> CGFloat {
    if dragged < index, index <= landing { return -pitch }
    if landing <= index, index < dragged { return pitch }
    return 0
  }
}
