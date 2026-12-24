import CoreGraphics
import WorkroomDomain

/// Something drawn in the title bar's row of flat tabs (#1005).
enum FlatTabCell: Hashable {
  case tab(FlatTabSlot)
  /// A workroom's, project root's or terminal group's name, which leads its tabs, or stands for them
  /// while it is folded.
  case group(TargetID)
}

/// Which of a window's flat tabs stay together (#1005): each split, numbered apart from the others,
/// and each group, which is the tabs of one target (`TargetID.groupsFlatTabs`).
struct FlatTabSplits: Equatable {
  /// Tabs split together within their workroom.
  var terminal: [FlatTabSlot: Int] = [:]
  /// Tabs of the workrooms shown side by side: every tab of each, whether or not it is on screen.
  var workroom: [FlatTabSlot: Int] = [:]
  /// Tabs that follow their target's name, by that target.
  var group: [FlatTabSlot: TargetID] = [:]
  /// The groups whose tabs are folded away behind their name.
  var folded: Set<TargetID> = []

  /// What VoiceOver adds to `slot`'s name, since only the panes show a split.
  func spoken(_ slot: FlatTabSlot) -> String? {
    var parts: [String] = []
    if let split = terminal[slot] {
      parts.append("in a split of \(terminal.values.filter { $0 == split }.count) tabs")
    }
    if workroom[slot] != nil { parts.append("in a workroom split") }
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
  }

  /// Where `slot` is drawn: itself, or its group's name while that is folded.
  func cell(of slot: FlatTabSlot) -> FlatTabCell {
    if let group = group[slot], folded.contains(group) { .group(group) } else { .tab(slot) }
  }
}

/// How one flat tab, or a target's group of them by its name, moves along the title bar (#1005). The
/// bar's drag, its preview, VoiceOver's moves and the sidebar's drag all ask this, so none of them
/// can break a split or a group:
///
/// - A tab in a terminal split takes the split with it, in pane order.
/// - A group's tab moves within the group and never out of it. Its name takes them all.
/// - A tab or group of a workroom split moves within the split's run of tabs; taken past the run's
///   edge, it moves the whole run, whose own order stays. A group's tab stays in its group there too.
/// - Nothing else lands inside a split or a group.
struct FlatTabReorder {
  /// A stretch of the bar that moves whole.
  private indirect enum Piece {
    case tab(FlatTabSlot)
    /// A terminal split's tabs.
    case split([FlatTabSlot])
    case group(TargetID, [Piece])
    /// A workroom split's tabs and groups.
    case workrooms([Piece])

    var slots: [FlatTabSlot] {
      switch self {
      case .tab(let slot): [slot]
      case .split(let slots): slots
      case .group(_, let pieces), .workrooms(let pieces): pieces.flatMap(\.slots)
      }
    }

    func holding(_ pieces: [Piece]) -> Piece {
      switch self {
      case .tab, .split: self
      case .group(let id, _): .group(id, pieces)
      case .workrooms: .workrooms(pieces)
      }
    }
  }

  /// Pieces beside each other, and which of them is, or holds, the one that moves.
  private struct Level {
    var pieces: [Piece]
    let index: Int
    var piece: Piece { pieces[index] }
  }

  /// From the whole bar down to the pieces beside the moving one.
  private let levels: [Level]
  /// The outermost level the moving piece can change: past a group, none.
  private let reach: Int
  private let folded: Set<TargetID>

  init?(_ cell: FlatTabCell, in slots: [FlatTabSlot], splits: FlatTabSplits) {
    let pieces = Self.runs(slots, by: { splits.workroom[$0] }).flatMap { split, run in
      let pieces = Self.groups(run, splits)
      return split == nil ? pieces : [.workrooms(pieces)]
    }
    guard let levels = Self.path(to: cell, in: pieces) else { return nil }
    self.levels = levels
    reach =
      levels.indices.dropFirst().last {
        if case .group = levels[$0 - 1].piece { true } else { false }
      } ?? 0
    folded = splits.folded
  }

  /// `slots` cut into stretches with one `key`, those with none between them being one too.
  private static func runs<Key: Equatable>(
    _ slots: [FlatTabSlot], by key: (FlatTabSlot) -> Key?
  ) -> [(key: Key?, slots: [FlatTabSlot])] {
    var runs: [(key: Key?, slots: [FlatTabSlot])] = []
    for slot in slots {
      let own = key(slot)
      if let last = runs.last, last.key == own {
        runs[runs.count - 1].slots.append(slot)
      } else {
        runs.append((own, [slot]))
      }
    }
    return runs
  }

  private static func groups(_ slots: [FlatTabSlot], _ splits: FlatTabSplits) -> [Piece] {
    runs(slots, by: { splits.group[$0] }).flatMap { group, run in
      let pieces = runs(run, by: { splits.terminal[$0] }).flatMap { split, run in
        split == nil ? run.map(Piece.tab) : [.split(run)]
      }
      return group.map { [.group($0, pieces)] } ?? pieces
    }
  }

  private static func path(to cell: FlatTabCell, in pieces: [Piece]) -> [Level]? {
    for (index, piece) in pieces.enumerated() {
      let level = Level(pieces: pieces, index: index)
      switch (piece, cell) {
      case (.tab(let slot), .tab(let moving)) where slot == moving: return [level]
      case (.split(let slots), .tab(let moving)) where slots.contains(moving): return [level]
      case (.group(let id, _), .group(let moving)) where id == moving: return [level]
      case (.group(_, let inner), _), (.workrooms(let inner), _):
        if let rest = path(to: cell, in: inner) { return [level] + rest }
      case (.tab, _), (.split, _): break
      }
    }
    return nil
  }

  // MARK: Moves

  /// The bar with the piece at `level` moved to `index` among those beside it.
  private func bar(moving level: Int, to index: Int) -> [Piece] {
    var pieces = levels[level].pieces
    pieces.insert(pieces.remove(at: levels[level].index), at: index)
    for outer in levels[..<level].reversed() {
      var outer = outer
      outer.pieces[outer.index] = outer.piece.holding(pieces)
      pieces = outer.pieces
    }
    return pieces
  }

  /// One place on, or back: past the next piece of its group or workroom split, or, at the split's
  /// edge, the whole split past what is beside it. Nil at the end of the bar or of its group.
  func order(steppingForward forward: Bool) -> [FlatTabSlot]? {
    for level in (reach..<levels.count).reversed() {
      let to = levels[level].index + (forward ? 1 : -1)
      if levels[level].pieces.indices.contains(to) {
        return bar(moving: level, to: to).flatMap(\.slots)
      }
    }
    return nil
  }

  /// With the tab at `index` among the bar's tabs, as near as its splits and group allow.
  func order(toIndex index: Int, of slot: FlatTabSlot) -> [FlatTabSlot] {
    let shown = levels[0].pieces.flatMap(\.slots)
    let from = shown.firstIndex(of: slot) ?? 0
    // Where each tab that isn't `slot` is once it is lifted out.
    let rest = shown.filter { $0 != slot }
    let place = Dictionary(uniqueKeysWithValues: rest.enumerated().map { ($1, $0) })
    for level in (reach..<levels.count).reversed() {
      let own = levels[level]
      if level > reach {
        let within = own.pieces.flatMap(\.slots).compactMap { place[$0] }
        guard own.pieces.count > 1, let first = within.first, let last = within.last,
          (first...last + 1).contains(index)
        else { continue }
      }
      // How many of the others are before the gap. One it falls inside is passed, going the way it
      // moved.
      let passed = own.pieces.enumerated().filter { at, piece in
        let places = piece.slots.compactMap { place[$0] }
        guard at != own.index, let first = places.first, let last = places.last else {
          return false
        }
        return index > from ? first < index : last < index
      }.count
      return bar(moving: level, to: passed).flatMap(\.slots)
    }
    return shown
  }

  // MARK: The drag

  /// A drag's preview: the order the bar would take, and how far each cell is drawn from its place.
  struct Preview {
    let order: [FlatTabSlot]
    let offsets: [FlatTabCell: CGFloat]
  }

  /// The tab or group dragged `translation` along the bar. What moves with it follows the pointer,
  /// kept within the tabs, or within its group; the others stand where the order it makes puts them.
  func preview(
    translation: CGFloat, width: @escaping (FlatTabCell) -> CGFloat, spacing: CGFloat
  ) -> Preview {
    let ruler = Ruler(width: width, spacing: spacing, folded: folded)
    // Where each level's pieces start, and the moving one's place within them.
    var start: CGFloat = 0
    var starts: [CGFloat] = []
    var leads: [CGFloat] = []
    for level in levels {
      starts.append(start)
      let lead = ruler.start(of: level.index, in: level.pieces)
      leads.append(lead)
      start += lead + ruler.lead(level.piece)
    }
    let last = levels.count - 1
    let from = starts[last] + leads[last]
    let to = starts[reach] + ruler.size(levels[reach].pieces)
    let size = ruler.size(levels[last].piece)
    let moved = min(
      max(translation, starts[reach] - from), max(starts[reach] - from, to - from - size))

    // How far each level's own piece has been taken: past the edge of the pieces inside it.
    var taken = Array(repeating: moved, count: levels.count)
    for level in (reach..<last).reversed() {
      let inner = levels[level + 1]
      let trailing = ruler.size(inner.pieces) - leads[level + 1] - ruler.size(inner.piece)
      let by = taken[level + 1]
      taken[level] = by > trailing ? by - trailing : min(0, by + leads[level + 1])
    }
    // The outermost that has gone anywhere is the one that moves.
    var bar = levels[0].pieces
    for level in reach..<levels.count {
      let own = levels[level]
      let index = TabReorder.dropTargetIndex(
        widths: own.pieces.map(ruler.size), draggedIndex: own.index, translation: taken[level],
        spacing: spacing)
      if index != own.index {
        bar = self.bar(moving: level, to: index)
        break
      }
    }

    let before = ruler.places(levels[0].pieces)
    var offsets = ruler.places(bar).reduce(into: [:]) { offsets, place in
      offsets[place.key] = place.value - (before[place.key] ?? 0)
    }
    for cell in ruler.places([levels[last].piece]).keys { offsets[cell] = moved }
    return Preview(order: bar.flatMap(\.slots), offsets: offsets)
  }

  /// How pieces measure in the row, every cell `spacing` from the next.
  private struct Ruler {
    let width: (FlatTabCell) -> CGFloat
    let spacing: CGFloat
    let folded: Set<TargetID>

    /// What a piece draws before the pieces inside it: a group's name.
    func lead(_ piece: Piece) -> CGFloat {
      if case .group(let id, _) = piece { width(.group(id)) + spacing } else { 0 }
    }

    func size(_ piece: Piece) -> CGFloat {
      switch piece {
      case .tab(let slot): width(.tab(slot))
      case .split(let slots):
        TabStripOverflow.runWidth(slots.map { width(.tab($0)) }, spacing: spacing)
      case .group(let id, _) where folded.contains(id): width(.group(id))
      case .group(_, let pieces), .workrooms(let pieces): lead(piece) + size(pieces)
      }
    }

    func size(_ pieces: [Piece]) -> CGFloat {
      TabStripOverflow.runWidth(pieces.map { size($0) }, spacing: spacing)
    }

    func start(of index: Int, in pieces: [Piece]) -> CGFloat {
      pieces[..<index].reduce(0) { $0 + size($1) + spacing }
    }

    /// Where each cell drawn for `pieces` starts.
    func places(_ pieces: [Piece]) -> [FlatTabCell: CGFloat] {
      var places: [FlatTabCell: CGFloat] = [:]
      add(pieces, at: 0, to: &places)
      return places
    }

    private func add(_ pieces: [Piece], at x: CGFloat, to places: inout [FlatTabCell: CGFloat]) {
      var x = x
      for piece in pieces {
        switch piece {
        case .tab(let slot): places[.tab(slot)] = x
        case .split(let slots): add(slots.map(Piece.tab), at: x, to: &places)
        case .group(let id, let inner):
          places[.group(id)] = x
          if !folded.contains(id) { add(inner, at: x + lead(piece), to: &places) }
        case .workrooms(let inner): add(inner, at: x, to: &places)
        }
        x += size(piece) + spacing
      }
    }
  }
}
