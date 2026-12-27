import CoreGraphics

// Pure geometry for the two horizontal tab strips — the terminal strip (`TerminalTabStrip`) and the
// Workrooms tab bar (`WorkroomTabBar`). Everything here is view-free so it's unit-testable, and
// shared so the two strips can't drift: drag-to-reorder (`TabReorder`, issue #23), the
// overflow/pinning decision and its constants (`TabStripOverflow` / `TabStripMetrics`, issue #129),
// and which tabs have a divider after them (`TabStripDividers`).

/// Pure drag-to-reorder math, shared by the terminal tab strip (`TerminalTabStrip`) and the
/// Workrooms tab bar (`WorkroomTabBar`, issue #23). Lifted out of `TerminalTabStrip` so the index
/// resolution and gap offsets are unit-testable without a view, and the two strips can't drift.
///
/// Operates on **position-indexed** chip widths (`widths[i]` is the natural width of the chip at
/// position `i`), so it's agnostic to what the chips are — terminal tabs (`UUID`) or workroom
/// targets (`String`). The caller maps its own model to a `[CGFloat]` before calling.
enum TabReorder {
  /// Where the dragged chip lands given its current translation: walk outward from `draggedIndex`,
  /// crossing each neighbour once the drag passes that neighbour's half-width (chip width +
  /// `spacing`). Reaches index 0 and the last slot.
  static func dropTargetIndex(
    widths: [CGFloat], draggedIndex di: Int, translation: CGFloat, spacing: CGFloat
  ) -> Int {
    var idx = di
    if translation > 0 {
      var accumulated: CGFloat = 0
      var j = di + 1
      while j < widths.count {
        let span = widths[j] + spacing
        if translation > accumulated + span / 2 {
          idx = j
          accumulated += span
          j += 1
        } else {
          break
        }
      }
    } else if translation < 0 {
      var accumulated: CGFloat = 0
      var j = di - 1
      while j >= 0 {
        let span = widths[j] + spacing
        if -translation > accumulated + span / 2 {
          idx = j
          accumulated += span
          j -= 1
        } else {
          break
        }
      }
    }
    return idx
  }

  /// Where the dragged chip lands given where the pointer is, for a drag that can also be let go on
  /// a tab (#652, a terminal's or group's title-bar tab onto another). `spans` are the chips' x
  /// extents as measured when the drag started; a neighbour that takes a drop (`joinable`) is
  /// crossed only once the pointer is past its drop band (`band`: the share of its width either
  /// side of the band), so over the band it stays put to be dropped on, and each neighbour moves
  /// once, never back and forth. Any other neighbour is crossed at its middle.
  static func dropTargetIndex(
    spans: [ClosedRange<CGFloat>], draggedIndex di: Int, pointerX x: CGFloat, joinable: [Bool],
    band: CGFloat
  ) -> Int {
    guard spans.indices.contains(di), joinable.count == spans.count else { return di }
    func crossing(_ j: Int, rightward: Bool) -> CGFloat {
      let span = spans[j]
      let share: CGFloat = joinable[j] ? (rightward ? 1 - band : band) : 0.5
      return span.lowerBound + (span.upperBound - span.lowerBound) * share
    }
    var idx = di
    if x > spans[di].upperBound {
      var j = di + 1
      while j < spans.count, x > crossing(j, rightward: true) {
        idx = j
        j += 1
      }
    } else if x < spans[di].lowerBound {
      var j = di - 1
      while j >= 0, x < crossing(j, rightward: false) {
        idx = j
        j -= 1
      }
    }
    return idx
  }

  /// Horizontal shift for a non-dragged chip at `index` so the row opens a gap at the drop `target`.
  /// `amount` is the dragged chip's width plus inter-chip spacing.
  static func gapShift(index: Int, draggedIndex: Int?, target: Int?, amount: CGFloat) -> CGFloat {
    guard let di = draggedIndex, let ti = target else { return 0 }
    if di < ti, index > di, index <= ti { return -amount }  // dragging right: slide left
    if di > ti, index >= ti, index < di { return amount }  // dragging left: slide right
    return 0
  }
}

/// Shared drag-to-reorder STATE for a horizontal tab strip (issue #23), generic over the chip
/// identity type (`TerminalTab.ID` for `TerminalTabStrip`, `SidebarID` for `WorkroomTabBar`) — the
/// stateful choreography around `TabReorder`'s pure math, which had drifted into two
/// hand-synchronized copies. Both strips independently discovered and fixed the SAME bug: `commit`
/// must resolve off the gesture's own final translation, never the live `translation` this type
/// tracks for rendering, because a fast/coarse drag's last `onChanged` sample can land short of
/// `onEnded`'s true displacement. Each strip owns one `@State private var drag = TabReorderDrag<ID>()`
/// and supplies its own commit action and drop-into-pane wiring as call-site closures — the
/// division of labor `TabReorder` already uses successfully. Both strips pass every translation
/// through `clamped` first, so a chip can't be dragged past either end of the run.
struct TabReorderDrag<ID: Hashable> {
  /// The chip currently dragging, or nil.
  private(set) var id: ID?
  /// Live translation for the render-time gap preview — NOT what `commit` resolves against.
  private(set) var translation: CGFloat = 0
  private(set) var widths: [ID: CGFloat] = [:]

  var isDragging: Bool { id != nil }

  /// The dragged chip's own measured width, or 0 while nothing is dragging / unmeasured.
  var draggedWidth: CGFloat { id.flatMap { widths[$0] } ?? 0 }

  mutating func setWidths(_ widths: [ID: CGFloat]) { self.widths = widths }

  /// `DragGesture.onChanged` handler: latches `id` on the first call for this drag (subsequent
  /// calls for a different id are ignored — mirrors both strips' `if draggingID == nil` guard),
  /// then records the live translation for the render pass.
  mutating func update(_ chipID: ID, translation: CGFloat) {
    if id == nil { id = chipID }
    guard id == chipID else { return }
    self.translation = translation
  }

  /// `translation` clamped so the chip at `index` in `ids` stays within the chip run: its leading
  /// edge stops at the run's leading end and its trailing edge at the last chip's trailing end, so
  /// it can't be pulled into the controls or across empty strip. Takes the chip by position, not
  /// from `id`: the first `onChanged` clamps before `update` latches `id`. Unclamped until measured.
  func clamped(_ translation: CGFloat, ids: [ID], index: Int, spacing: CGFloat) -> CGFloat {
    guard ids.indices.contains(index), let chipWidth = widths[ids[index]] else {
      return translation
    }
    let all = ids.map { widths[$0] ?? 0 }
    let start = all[..<index].reduce(0) { $0 + $1 + spacing }
    let end = TabStripOverflow.runWidth(all, spacing: spacing) - chipWidth - start
    return min(max(translation, -start), max(-start, end))
  }

  /// Where the dragged chip would land right now, for the render-time gap preview. `nil` while
  /// nothing is dragging, the dragged id isn't present in `ids`, or `suspendedByPaneDrag` is true
  /// (a chip dragged down into a pane stops opening a reorder gap).
  func dropIndex(ids: [ID], spacing: CGFloat, suspendedByPaneDrag: Bool) -> Int? {
    guard !suspendedByPaneDrag, let id, let di = ids.firstIndex(of: id) else { return nil }
    return TabReorder.dropTargetIndex(
      widths: ids.map { widths[$0] ?? 0 }, draggedIndex: di, translation: translation,
      spacing: spacing)
  }

  /// Resolve + clear the drag on drop. `finalTranslation` must be the gesture's own final value
  /// (`onEnded`'s `value.translation`), never `translation` above — see the type's doc. Returns
  /// the reorder to perform (`from`/`to` position indices), or `nil` when nothing was dragging or
  /// the drop index didn't move (a caller that always wants to call its move action anyway can
  /// ignore the nil case and use `id`/`ids.firstIndex(of:)` itself, but neither strip needs that).
  mutating func commit(ids: [ID], spacing: CGFloat, finalTranslation: CGFloat) -> (
    from: Int, to: Int
  )? {
    defer {
      id = nil
      translation = 0
    }
    guard let id, let di = ids.firstIndex(of: id) else { return nil }
    let ti = TabReorder.dropTargetIndex(
      widths: ids.map { widths[$0] ?? 0 }, draggedIndex: di, translation: finalTranslation,
      spacing: spacing)
    return ti != di ? (di, ti) : nil
  }

  /// Clear the drag without resolving a reorder (e.g. dropped into a pane instead).
  mutating func cancel() {
    id = nil
    translation = 0
  }
}

/// Geometry both tab strips must agree on (issue #129). One home, because the title-bar Workrooms bar
/// and the terminal strip are on screen at the same time — a fade or gutter that differs between them
/// is directly comparable, so a per-view copy of these numbers would drift visibly.
enum TabStripMetrics {
  /// Gap between the scrolling chip run and the pinned trailing controls, so a clipped chip never
  /// abuts them. Passed as the `spacing:` of the controls' `safeAreaInset`, which also *reserves* the
  /// controls' own width — so this is the only hand-set number in that relationship.
  static let gutter: CGFloat = 8
  /// Width of the dissolve at the scroller's trailing edge, so a clipped chip fades out instead of
  /// being cut mid-glyph. Deliberately equal to the scroll content's trailing inset: at full
  /// scroll-end the ramp then lands on empty margin and the last chip renders crisp, so the fade only
  /// ever dissolves content that really is cut off.
  static let fade: CGFloat = 8
  /// The *inline* "+"'s own leading pad (it hugs the last chip). Applied by the call site, not by the
  /// button, so the button's measured width stays free of positioning padding.
  static let inlineAddLead: CGFloat = 2
  /// Sub-pixel slack in the overflow comparison, so a live window resize can't thrash the mode on
  /// rounding alone.
  static let epsilon: CGFloat = 0.5
  /// Widest a chip's title renders before it tail-truncates (the ellipsis + tooltip carry the rest).
  /// One number for both strips *and* the workroom pane header, which deliberately matches them: all
  /// three can be on screen at once, so a per-view copy — this was three, each cross-referenced only by
  /// comment — is directly comparable and drifts visibly. Note a workroom chip spends it on two names
  /// (project + workroom) against a terminal chip's one, so it starts truncating sooner.
  ///
  /// The DETAIL PANEL's title bar (`PaneTitleBar`, issue #150) is the deliberate exception: it exists
  /// precisely so a pane's identity is readable when the chip's cap has cut it, so capping it here too
  /// would be capping the fix. It takes whatever width its toolbar leaves instead.
  static let maxChipTitle: CGFloat = 180

  /// Every flat tab's width in a row with `room` for `count` of them, `spacing` apart (#1005): an
  /// equal share, so they narrow together as tabs open or the window shrinks, down to
  /// `flatTabWidths`' least, and then the row scrolls.
  ///
  /// Worked out from the room and the count, never from how wide the row came out, which it decides.
  static func flatTabWidth(room: CGFloat, count: Int, spacing: CGFloat) -> CGFloat {
    guard room > 0, count > 0 else { return flatTabWidths.lowerBound }
    let share = (room + spacing) / CGFloat(count) - spacing
    // Whole points, rounded down: a share rounded up would overflow the row.
    return min(max(share.rounded(.down), flatTabWidths.lowerBound), flatTabWidths.upperBound)
  }

  /// The least is an easy target, whose shortest titles stay clear of the ✕ that covers its end under
  /// the pointer. The most keeps a few tabs from stretching across a wide window.
  static let flatTabWidths: ClosedRange<CGFloat> = 100...220

  /// The corners of the title bar's tabs, a tab per workroom's and flat ones' alike: rounder than a
  /// pane tab's.
  static let titleBarTabRadius: CGFloat = 10

  /// A pane tab's height. Fixed, so the row is centred by construction whatever its tallest glyph:
  /// it used to come from the row plus 6pt above and below, about 27pt with the ✕ in the row.
  static let chipHeight: CGFloat = 24
}

/// Which tabs of a row have a divider after them: every one, the last included, but for those beside
/// the selected tab or the one under the pointer, whose own fill marks its ends.
enum TabStripDividers {
  static func isShown<ID: Equatable>(
    after index: Int, of ids: [ID], active: ID?, hovered: ID?
  ) -> Bool {
    ids[index...].prefix(2).allSatisfy { $0 != active && $0 != hovered }
  }
}

/// The overflow decision for a horizontal tab strip (issue #129): does the *inline* layout — the chip
/// run with the "+" hugging the last chip — still fit the width available to it? When it doesn't, the
/// trailing controls lift out of the scroller and pin at its trailing edge, so the "+" is always
/// reachable.
enum TabStripOverflow {
  /// Natural width of a chip run: every chip plus the inter-chip spacing.
  static func runWidth(_ widths: [CGFloat], spacing: CGFloat) -> CGFloat {
    guard !widths.isEmpty else { return 0 }
    return widths.reduce(0, +) + spacing * CGFloat(widths.count - 1)
  }

  /// Whether the trailing controls must pin.
  ///
  /// Takes **only** quantities that are independent of where those controls currently sit, so the
  /// answer cannot depend on the layout it selects: the predicate has one fixed point and cannot
  /// oscillate as the window resizes. There is deliberately no `isPinned` parameter — a
  /// "scroll content vs viewport" comparison *would* oscillate, because lifting the controls out
  /// shrinks the content and the viewport by different amounts, leaving a band of widths that pins,
  /// then fits, then pins.
  ///
  /// - Parameters:
  ///   - runWidth: measured width of the whole chip run.
  ///   - add: the trailing controls' intrinsic width, without any positioning pad.
  ///   - available: width the strip has for the chips + controls (its own width minus any
  ///     fixed-size sibling such as the per-tab toolbar).
  ///   - leadingInset: the row's leading inset (4pt in a workroom split, else 8pt).
  ///   - inlineAddLead: gap between the run and the controls while inline (spacing + their own pad).
  static func pinsControls(
    runWidth: CGFloat, add: CGFloat, available: CGFloat,
    leadingInset: CGFloat, inlineAddLead: CGFloat, gutter: CGFloat = TabStripMetrics.gutter,
    epsilon: CGFloat = TabStripMetrics.epsilon
  ) -> Bool {
    // Nothing measured yet (first layout pass): render inline. Every input is branch-independent, so
    // the correction that follows happens exactly once — it can't become a loop.
    guard available > 0, runWidth > 0, add > 0 else { return false }
    let width =
      inlineWidth(
        runWidth: runWidth, add: add, leadingInset: leadingInset, inlineAddLead: inlineAddLead)
    return width + gutter > available + epsilon
  }

  /// The widest chip run that `pinsControls` still says fits, from the same quantities; 0 until they
  /// are measured.
  static func room(
    add: CGFloat, available: CGFloat, leadingInset: CGFloat, inlineAddLead: CGFloat,
    gutter: CGFloat = TabStripMetrics.gutter
  ) -> CGFloat {
    guard available > 0, add > 0 else { return 0 }
    return max(
      available - gutter
        - inlineWidth(
          runWidth: 0, add: add, leadingInset: leadingInset, inlineAddLead: inlineAddLead), 0)
  }

  /// Width of the row laid out inline: inset, chip run, the gap, then the controls. Shared by the pin
  /// predicate (which adds the gutter) and the strip's interaction shape.
  static func inlineWidth(
    runWidth: CGFloat, add: CGFloat, leadingInset: CGFloat, inlineAddLead: CGFloat
  ) -> CGFloat {
    leadingInset + runWidth + inlineAddLead + add
  }
}
