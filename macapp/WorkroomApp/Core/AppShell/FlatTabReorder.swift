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
/// - A workroom split's tabs and groups move as one, in pane order, but for a group's own tabs, which
///   still move within it.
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

  /// The pieces the moving one is among, which it never leaves: its group's, or the bar's.
  private let own: Level
  /// What those are inside, from the whole bar down. None for the bar's own.
  private let outer: [Level]
  private let folded: Set<TargetID>

  init?(_ cell: FlatTabCell, in slots: [FlatTabSlot], splits: FlatTabSplits) {
    let pieces = Self.runs(slots, by: { splits.workroom[$0] }).flatMap { split, run in
      let pieces = Self.groups(run, splits)
      return split == nil ? pieces : [.workrooms(pieces)]
    }
    guard let levels = Self.path(to: cell, in: pieces), let own = levels.last else { return nil }
    self.own = own
    outer = levels.dropLast()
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
      case (.group(_, let inner), _):
        if let rest = path(to: cell, in: inner) { return [level] + rest }
      case (.workrooms(let inner), _):
        // A tab or group of the split itself takes all of it; a tab of one of its groups doesn't.
        if let rest = path(to: cell, in: inner) {
          return rest.count == 1 ? [level] : [level] + rest
        }
      case (.tab, _), (.split, _): break
      }
    }
    return nil
  }

  // MARK: Moves

  /// The bar with the moving piece at `index` among those beside it.
  private func bar(movedTo index: Int) -> [Piece] {
    var pieces = own.pieces
    pieces.insert(pieces.remove(at: own.index), at: index)
    for level in outer.reversed() {
      var level = level
      level.pieces[level.index] = level.piece.holding(pieces)
      pieces = level.pieces
    }
    return pieces
  }

  /// One place on, or back. Nil at the end of the bar or of its group.
  func order(steppingForward forward: Bool) -> [FlatTabSlot]? {
    let to = own.index + (forward ? 1 : -1)
    return own.pieces.indices.contains(to) ? bar(movedTo: to).flatMap(\.slots) : nil
  }

  /// With the tab at `index` among the bar's tabs, as near as its splits and group allow.
  func order(toIndex index: Int, of slot: FlatTabSlot) -> [FlatTabSlot] {
    let shown = (outer.first ?? own).pieces.flatMap(\.slots)
    let from = shown.firstIndex(of: slot) ?? 0
    // Where each tab that isn't `slot` is once it is lifted out.
    let rest = shown.filter { $0 != slot }
    let place = Dictionary(uniqueKeysWithValues: rest.enumerated().map { ($1, $0) })
    // How many of the others are before the gap. One it falls inside is passed, going the way it
    // moved.
    let passed = own.pieces.enumerated().filter { at, piece in
      let places = piece.slots.compactMap { place[$0] }
      guard at != own.index, let first = places.first, let last = places.last else { return false }
      return index > from ? first < index : last < index
    }.count
    return bar(movedTo: passed).flatMap(\.slots)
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
    let lead = ruler.start(of: own.index, in: own.pieces)
    let moved = min(
      max(translation, -lead),
      max(-lead, ruler.size(own.pieces) - lead - ruler.size(own.piece)))
    let index = TabReorder.dropTargetIndex(
      widths: own.pieces.map(ruler.size), draggedIndex: own.index, translation: moved,
      spacing: spacing)
    let bar = bar(movedTo: index)

    let before = ruler.places((outer.first ?? own).pieces)
    var offsets = ruler.places(bar).reduce(into: [:]) { offsets, place in
      offsets[place.key] = place.value - (before[place.key] ?? 0)
    }
    for cell in ruler.places([own.piece]).keys { offsets[cell] = moved }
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
