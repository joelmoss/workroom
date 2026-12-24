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
  /// Standalone terminals' tabs, by whose they are: the terminal, and any file opened beside it.
  var standalone: [FlatTabSlot: TargetID] = [:]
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
/// - A tab in a terminal split takes the split with it, in pane order. So does a standalone
///   terminal's the files opened beside it.
/// - A group's tab moves within the group. Its name takes them all. Only a drag takes a terminal out
///   of its group or into another, or a whole group into another (`landing(at:)`).
/// - A workroom split's tabs and groups move as one, in pane order, but for a group's own tabs, which
///   still move within it.
/// - Nothing else lands inside a split or a group.
struct FlatTabReorder {
  /// A stretch of the bar that moves whole.
  private indirect enum Piece {
    case tab(FlatTabSlot)
    /// A terminal split's tabs, or a standalone terminal's with files opened beside it.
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
  private let cell: FlatTabCell

  init?(_ cell: FlatTabCell, in slots: [FlatTabSlot], splits: FlatTabSplits) {
    let pieces = Self.runs(slots, by: { splits.workroom[$0] }).flatMap { split, run in
      let pieces = Self.groups(run, splits)
      return split == nil ? pieces : [.workrooms(pieces)]
    }
    guard let levels = Self.path(to: cell, in: pieces), let own = levels.last else { return nil }
    self.own = own
    outer = levels.dropLast()
    folded = splits.folded
    self.cell = cell
  }

  /// The whole bar as it is.
  private var whole: [Piece] { (outer.first ?? own).pieces }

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
      guard let group else {
        return runs(run, by: { splits.standalone[$0] }).flatMap { standalone, run in
          standalone == nil || run.count == 1 ? tabs(run, splits) : [.split(run)]
        }
      }
      return [.group(group, tabs(run, splits))]
    }
  }

  private static func tabs(_ slots: [FlatTabSlot], _ splits: FlatTabSplits) -> [Piece] {
    runs(slots, by: { splits.terminal[$0] }).flatMap { split, run in
      split == nil ? run.map(Piece.tab) : [.split(run)]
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
    let shown = whole.flatMap(\.slots)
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
    /// How much longer each group gets as tabs join or leave it.
    var resized: [TargetID: CGFloat] = [:]
    /// What the dragged tab or group would join.
    var target: FlatTabCell? = nil
    /// Nothing makes room for it there, so the target is drawn in front of it.
    var isBehindTarget = false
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

    var offsets = offsets(to: bar, ruler)
    for cell in ruler.places([own.piece]).keys { offsets[cell] = moved }
    return Preview(order: bar.flatMap(\.slots), offsets: offsets)
  }

  /// How far each cell of `bar` is from where it is now.
  private func offsets(to bar: [Piece], _ ruler: Ruler) -> [FlatTabCell: CGFloat] {
    let before = ruler.places(whole)
    return ruler.places(bar).reduce(into: [:]) { offsets, place in
      offsets[place.key] = place.value - (before[place.key] ?? 0)
    }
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

// MARK: Where a drag lets go

extension FlatTabReorder {
  /// Where what is dragged would go, by where the pointer is.
  enum Landing: Equatable {
    /// A tab among the tabs of this group, not its own, just before `before` (nil: after its last).
    /// Its terminal moves there alone, out of any split it is in.
    case join(TargetID, before: FlatTabSlot?)
    /// On the middle of a standalone terminal's tab, or, for a group, of another group.
    case onto(FlatTabCell)
    /// Between others: at `index` among what the bar moves whole, without what is dragged, just
    /// after `after` and before `before`. A group's tab becomes a standalone terminal there; anything
    /// else has only moved along the bar.
    case between(index: Int, after: FlatTabSlot?, before: FlatTabSlot?)
  }

  /// `x` along the bar's row, which is `row`, held at the edge of what shows of it (`visible`) on a
  /// side where more is scrolled out of sight. Past an end that shows, it is as it is.
  static func reach(_ x: CGFloat, along row: CGRect, visible: CGRect) -> CGFloat {
    let from = visible.minX > row.minX + 1 ? visible.minX : -.infinity
    let to = visible.maxX < row.maxX - 1 ? visible.maxX : .infinity
    return min(max(x, from), max(from, to))
  }

  /// How far inside an unfolded group its ends still count as beside it, so that a tab can be let go
  /// between two groups, which have next to no room between them.
  private static let groupEdge: CGFloat = 12

  /// Where the drag lands with the pointer at `x` along the bar as it was when the drag began, by
  /// what `takes` allows: whatever refuses it is passed at its middle. Nil where it goes by the
  /// distance dragged (`preview(translation:)`): among its own group's tabs, or with the rest of a
  /// workroom split.
  func landing(
    at x: CGFloat, width: @escaping (FlatTabCell) -> CGFloat, spacing: CGFloat,
    takes: (Landing) -> Bool
  ) -> Landing? {
    let ruler = Ruler(width: width, spacing: spacing, folded: folded)
    var start: CGFloat = 0
    for (index, piece) in whole.enumerated() {
      let end = start + ruler.size(piece)
      defer { start = end + spacing }
      guard x <= end else { continue }
      var units = [piece]
      if case .workrooms(let inner) = piece { units = inner }
      var left = start
      for unit in units {
        let right = left + ruler.size(unit)
        defer { left = right + spacing }
        guard x <= right else { continue }
        // Nothing lands between the members of a workroom split: beside it, at the nearer end.
        func beside(after: Bool) -> Landing? {
          let after = units.count == 1 ? after : x > (start + end) / 2
          return between(at: after ? index + 1 : index, takes: takes)
        }
        guard x >= left else { return beside(after: false) }
        if isDragged(unit) { return between(at: index, takes: takes) }
        if case .group(let id, _) = unit, id == home { return nil }
        if let on = landing(on: unit, from: left, to: right, at: x, ruler), takes(on) { return on }
        return beside(after: x > (left + right) / 2)
      }
    }
    return between(at: whole.count, takes: takes)
  }

  /// Where it would land in `unit`, drawn from `left` to `right`. Nil near its ends, which are beside
  /// it.
  private func landing(
    on unit: Piece, from left: CGFloat, to right: CGFloat, at x: CGFloat, _ ruler: Ruler
  ) -> Landing? {
    let quarter = (right - left) / 4
    let isMiddle = x >= left + quarter && x <= right - quarter
    switch (unit, cell) {
    case (.tab(let other), _): return isMiddle ? .onto(.tab(other)) : nil
    case (.group(let id, _), .group): return isMiddle ? .onto(.group(id)) : nil
    case (.group(let id, _), .tab) where folded.contains(id):
      return isMiddle ? .join(id, before: nil) : nil
    case (.group(let id, let inner), .tab):
      guard x >= left + Self.groupEdge, x <= right - Self.groupEdge else { return nil }
      var tab = left + ruler.lead(unit)
      for piece in inner {
        let size = ruler.size(piece)
        if x < tab + size / 2 { return .join(id, before: piece.slots.first) }
        tab += size + ruler.spacing
      }
      return .join(id, before: nil)
    case (.split(let slots), _):
      // A standalone terminal's, a group's being inside the group: on the middle of any of its tabs.
      var tab = left
      for slot in slots {
        let size = ruler.width(.tab(slot))
        if x >= tab + size / 4, x <= tab + size * 3 / 4 { return .onto(.tab(slot)) }
        tab += size + ruler.spacing
      }
      return nil
    case (.workrooms, _): return nil
    }
  }

  /// Between what is before `index` in the bar and what is from it on.
  private func between(at index: Int, takes: (Landing) -> Bool) -> Landing? {
    let rest = lifting(from: whole)
    var index = index
    if home == nil {
      // One of a workroom split's own moves only with the others.
      guard isDragged(own.piece) else { return nil }
      if index > own.index { index -= 1 }
    }
    let landing = Landing.between(
      index: index, after: rest[..<index].last { !$0.slots.isEmpty }?.slots.last,
      before: rest[index...].first { !$0.slots.isEmpty }?.slots.first)
    return home == nil || takes(landing) ? landing : nil
  }

  /// The group the dragged tab is in. Nil for a tab in none, and for a group.
  private var home: TargetID? {
    for level in outer { if case .group(let id, _) = level.piece { return id } }
    return nil
  }

  private func isDragged(_ piece: Piece) -> Bool {
    switch (piece, cell) {
    case (.tab(let slot), .tab(let dragged)): slot == dragged
    case (.group(let id, _), .group(let dragged)): id == dragged
    default: false
    }
  }

  /// What is dragged, alone: a tab without its split.
  private var dragged: Piece? {
    if case .tab(let slot) = cell { return .tab(slot) }
    if isDragged(own.piece) { return own.piece }
    if case .workrooms(let inner) = own.piece { return inner.first(where: isDragged) }
    return nil
  }

  /// `pieces` without what is dragged. A group its last tab leaves keeps its name's place.
  private func lifting(from pieces: [Piece]) -> [Piece] {
    pieces.compactMap { piece in
      if isDragged(piece) { return nil }
      switch piece {
      case .tab: return piece
      case .split(let slots): return .split(slots.filter { .tab($0) != cell })
      case .group(_, let inner), .workrooms(let inner): return piece.holding(lifting(from: inner))
      }
    }
  }

  /// `pieces` with `joining` among group `id`'s, before the piece `before` leads.
  private static func inserting(
    _ joining: [Piece], into id: TargetID, before: FlatTabSlot?, in pieces: [Piece]
  ) -> [Piece] {
    pieces.map { piece in
      switch piece {
      case .tab, .split: return piece
      case .workrooms(let inner):
        return piece.holding(inserting(joining, into: id, before: before, in: inner))
      case .group(let own, var inner):
        guard own == id else { return piece }
        let index = before.flatMap { lead in inner.firstIndex { $0.slots.contains(lead) } }
        inner.insert(contentsOf: joining, at: index ?? inner.count)
        return piece.holding(inner)
      }
    }
  }

  /// The drag at `translation` along the bar over `landing`, or, `landed`, let go there: what is
  /// dragged follows the pointer, then goes to its place. A folded group, and anything it lands on
  /// whole, makes no room till it is let go, so nothing moves under the pointer. Nil for a landing
  /// the bar no longer has, a tab having closed since.
  func preview(
    of landing: Landing, landed: Bool, translation: CGFloat,
    width: @escaping (FlatTabCell) -> CGFloat, spacing: CGFloat
  ) -> Preview? {
    guard let dragged else { return nil }
    let ruler = Ruler(width: width, spacing: spacing, folded: folded)
    var bar = lifting(from: whole)
    var resized: [TargetID: CGFloat] = [:]
    if let home { resized[home] = -(ruler.size(dragged) + spacing) }
    var target: FlatTabCell?
    /// Whose place it takes, let go.
    var place = cell
    var makesRoom = true
    switch landing {
    case .join(let id, let before):
      target = .group(id)
      if folded.contains(id) {
        place = .group(id)
        makesRoom = false
      } else {
        bar = Self.inserting([dragged], into: id, before: before, in: bar)
        resized[id] = ruler.size(dragged) + spacing
      }
    case .onto(let other):
      target = other
      place = other
      makesRoom = false
      // Its tabs go after the other group's.
      if landed, case .group(let id) = other, case .group(let own, let tabs) = dragged,
        !folded.contains(id), !folded.contains(own), let first = tabs.first?.slots.first
      {
        bar = Self.inserting(tabs, into: id, before: nil, in: bar)
        resized[id] = ruler.size(tabs) + spacing
        place = .tab(first)
        makesRoom = true
      }
    case .between(let index, _, _):
      guard index <= bar.count else { return nil }
      bar.insert(dragged, at: index)
    }
    if !makesRoom, !landed {
      bar = whole
      resized = [:]
    }
    let start = ruler.places(whole)[cell] ?? 0
    var offsets = offsets(to: bar, ruler)
    if landed {
      offsets[cell] = (ruler.places(bar)[place] ?? start) - start
    } else {
      for cell in ruler.places([dragged]).keys { offsets[cell] = max(translation, -start) }
    }
    return Preview(
      order: bar.flatMap(\.slots), offsets: offsets, resized: resized, target: target,
      isBehindTarget: !makesRoom)
  }
}
