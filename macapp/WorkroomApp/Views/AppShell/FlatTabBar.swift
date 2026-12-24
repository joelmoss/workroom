import AppKit
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomVCS

/// The title bar's tabs with Show grouped tabs in title bar on (#1005): every tab open in the
/// window in one row, whichever target it belongs to. `WorkroomTabBar` is its grouped
/// counterpart, and the strips above the panes go while this is shown.
///
/// It reads the tabs' order, splits and focus, never a tab's own title or status, which each tab
/// reads for itself (`FlatTabChip`), so a busy terminal re-runs its own tab and not the bar.
///
/// The tabs of a workroom, a project root or a terminal group stand together after its name
/// (`FlatGroupChip`), which folds them away and shows them again: a group, here. The group on screen
/// lies on a tray; any other is only set apart by the hairlines at its ends, since a tray in the bar
/// reads as a selection.
///
/// A tab dragged along it reorders among its group's, and past their ends moves its terminal into
/// another group or out on its own (`FlatTabReorder.landing`). Let go on the panes the tab splits
/// them; out of the window it gets a window of its own; on a sidebar row it moves there, as a
/// strip's tab does. A group's name drags the whole group, as its grouped tab does: onto the middle
/// of another they become one, as a terminal does with a standalone terminal's tab.
struct FlatTabBar: View {
  #if DEBUG
    /// How many times the body has run, read by `FlatTabsTests`.
    static var bodyPasses = 0
  #endif
  /// The live drag of a tab over the panes of another workroom than its own, which the split view
  /// previews: shared with it as `WorkroomTabBar.chipPaneDrag` is.
  @Binding var paneDrag: WorkroomPaneDrag?
  /// `WorkroomTabBar.localize` and `dropTarget`.
  let localize: (CGPoint) -> CGPoint?
  let dropTarget: (CGPoint) -> (sid: SidebarID, edge: PaneEdge, rect: CGRect)?

  @EnvironmentObject private var store: AppStore
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.themeTokens) private var tokens

  /// `Defaults[.showTitleBarTabs]`, held here for the reason `WorkroomTabBar.showsTabs` is.
  @State private var showsTabs = Defaults[.showTitleBarTabs]
  /// `showsTabs` once the tabs' last coming or going had settled.
  @State private var settledShowsTabs = Defaults[.showTitleBarTabs]
  @State private var hovered: FlatTabCell?
  @State private var drag: Drag?
  /// Where the bar and its tabs are, for telling a right-click on a tab from one beside it.
  @State private var places = Places()
  /// Which tabs are scrolled into view, and how wide each is.
  @State private var layout = FlatTabLayout()
  /// The room the bar has, in steps, so a window resize re-runs it only as the names' room changes.
  @State private var width: CGFloat = 0
  /// What was folded once the last fold or unfold had settled. Nil before the bar first shows.
  @State private var settledFolds: Set<TargetID>?
  /// The last tab clicked, so a second click soon after keeps a preview tab open, as on a strip.
  @State private var lastClick: (slot: FlatTabSlot, at: Date)?

  private let tabSpacing = Spacing.xs
  /// Everything a fold moves goes by this one curve, so the tabs beside the ones going away close up
  /// exactly as those are covered.
  private static let foldAnimation = Animation.smooth(duration: 0.25)
  fileprivate static let runSpace = "flatTabRun"

  /// Measurements nothing renders from.
  private final class Places {
    weak var run: NSView?
    var frames: [FlatTabCell: CGRect] = [:]

    func isOverTab(_ screenPoint: CGPoint) -> Bool {
      guard let point = inRow(screenPoint) else { return false }
      return frames.values.contains { $0.contains(point) }
    }

    /// How far along the row `screenPoint` is, past its ends included, but no further than what
    /// shows of a row that is scrolled (`shown`): the tabs beyond are out of sight, or under the
    /// buttons. Nil well above or below it.
    func along(_ screenPoint: CGPoint, shown: CGRect) -> CGFloat? {
      guard let run, let point = inRow(screenPoint),
        (-10...run.bounds.height + 10).contains(point.y)
      else { return nil }
      return FlatTabReorder.reach(point.x, along: run.bounds, visible: shown)
    }

    private func inRow(_ screenPoint: CGPoint) -> CGPoint? {
      guard let run, let window = run.window else { return nil }
      let row = window.convertToScreen(run.convert(run.bounds, to: nil))
      return CGPoint(x: screenPoint.x - row.minX, y: row.maxY - screenPoint.y)
    }
  }

  /// A tab, or a group by its name, being dragged. The tabs keep their places while it is, and are
  /// only drawn elsewhere.
  private struct Drag {
    let cell: FlatTabCell
    /// Each tab's and group name's width as the drag started.
    let widths: [FlatTabCell: CGFloat]
    var translation: CGFloat
    /// It is over something other than the bar that takes it, so the bar opens no gap.
    var leftBar = false
    /// Where in the bar it would go, by where the pointer is.
    var landing: FlatTabReorder.Landing?
    /// Let go over `landing`, and going there: its first tab, and the group that was in, till the
    /// store has moved it.
    var leaving: Leaving?

    struct Leaving {
      let slot: FlatTabSlot
      let home: TargetID?
    }

    /// Whether the store has moved its terminals, so the row itself now shows them there.
    func hasLanded(_ splits: FlatTabSplits) -> Bool {
      guard let leaving else { return false }
      return splits.group[leaving.slot] != leaving.home
    }
  }

  /// A tab beside the others, or a group with all of its tabs.
  private enum Stretch {
    case tab(FlatTabItem)
    case group(TargetID, [FlatTabItem])

    var cell: FlatTabCell {
      switch self {
      case .tab(let item): .tab(item.slot)
      case .group(let id, _): .group(id)
      }
    }

    var sid: SidebarID {
      switch self {
      case .tab(let item): item.sid
      case .group(_, let items): items[0].sid
      }
    }

    static func of(_ tabs: [FlatTabItem], _ splits: FlatTabSplits) -> [Stretch] {
      var stretches: [Stretch] = []
      for item in tabs {
        guard let id = splits.group[item.slot] else {
          stretches.append(.tab(item))
          continue
        }
        if case .group(id, let items) = stretches.last {
          stretches[stretches.count - 1] = .group(id, items + [item])
        } else {
          stretches.append(.group(id, [item]))
        }
      }
      return stretches
    }
  }

  /// What one pass of the row draws its tabs from.
  private struct Row {
    let splits: FlatTabSplits
    let contexts: [SidebarID: OpenTabsTabContext]
    let maxTitle: CGFloat
    let selected: FlatTabSlot?
    let preview: FlatTabReorder.Preview?
    /// The tab let go has just moved to where the preview drew it, so nothing slides.
    let landed: Bool
    /// Where a terminal dragged from elsewhere would go: one of this window's, and a Quick Terminal
    /// pane's workroom.
    let incoming: PaneDropZone?
    let incomingPane: SidebarID?

    /// Whether what is dragged from elsewhere would join all of `sid`.
    func takesDrop(_ sid: SidebarID) -> Bool {
      incomingPane == sid || incoming == .target(sid)
    }

    /// The cell that shows the selection.
    var active: FlatTabCell? { selected.map(splits.cell) }
  }

  var body: some View {
    #if DEBUG
      Self.bodyPasses += 1
    #endif
    let tabs = showsTabs ? store.flatTabs() : []
    let selected = store.selectedFlatTab
    let contexts = store.flatTabContexts(tabs)
    let splits = store.flatTabSplits(tabs)
    let fold = reduceMotion ? nil : Self.foldAnimation
    return OverflowingTabScroller(
      leadingInset: 8, spacing: tabSpacing, inlineLead: 0,
      scrollTarget: showsTabs ? selected.map(splits.cell) : nil, scrollSuspended: drag != nil,
      alwaysPins: true,
      // A fold, or the tabs coming back, can end an overflow or start one, and moves what was
      // scrolled to.
      flipAnimation: isSettled(splits) ? nil : fold,
      keepsTargetInView: { [layout] in layout.keepsSelection }
    ) { _ in
      run(tabs, splits: splits, contexts: contexts, selected: selected)
    } controls: {
      HStack(spacing: tabSpacing) {
        FlatWaitingTab(
          tabs: tabs, splits: splits, contexts: contexts, layout: layout, trailing: true)
        TitleBarButtons()
      }
      .fixedSize()
      .background { ViewAnchor { [store] in store.flatTabButtons = $0 } }
    }
    .animation(fold, value: splits.folded)
    .onChange(of: splits.folded) { [layout] old, new in
      // Tabs folding away before the selected one can take it out of sight. Ones that unfold are
      // what is wanted on screen, wherever that leaves it.
      var before = splits
      before.folded = old
      layout.keepsSelection =
        old.isSubset(of: new)
        && selected.map { layout.visible.contains(before.cell(of: $0)) } ?? false
    }
    .task(id: splits.folded) {
      // Long enough for the overflow's own change, which lands a layout pass after the fold.
      if settledFolds != nil { try? await Task.sleep(for: .milliseconds(450)) }
      if !Task.isCancelled, settledFolds != splits.folded { settledFolds = splits.folded }
    }
    .task(id: showsTabs) {
      guard settledShowsTabs != showsTabs else { return }
      try? await Task.sleep(for: .milliseconds(450))
      if !Task.isCancelled { settledShowsTabs = showsTabs }
    }
    .overlay(alignment: .leading) {
      FlatWaitingTab(
        tabs: tabs, splits: splits, contexts: contexts, layout: layout, trailing: false)
    }
    .onGeometryChange(for: CGFloat.self) {
      ($0.size.width / 20).rounded(.down) * 20
    } action: {
      width = $0
    }
    // As `WorkroomTabBar`: the window moves by the empty bar, never by a tab.
    .background(WindowMovableController(movable: drag == nil && hovered == nil))
    .background(TitlebarContextMenu(isOverTab: { [places] in places.isOverTab($0) }))
    .task { await followsShowTitleBarTabs() }
    // The grouped bar's measurements would go on taking drops for tabs that aren't there.
    .onAppear {
      store.workroomTabFrames = [:]
      store.workroomTabRun = nil
    }
    .paneHost(store)
    .environmentObject(store.terminals.codingAgentManager)
  }

  /// Whether nothing that animates the row's width is under way: a fold, or the tabs coming or going.
  private func isSettled(_ splits: FlatTabSplits) -> Bool {
    settledShowsTabs == showsTabs && (settledFolds == nil || settledFolds == splits.folded)
  }

  /// Shows or hides the tabs as "Show tabs in the title bar" changes, faded, at once under Reduce
  /// Motion.
  private func followsShowTitleBarTabs() async {
    for await shown in Defaults.updates(.showTitleBarTabs) where shown != showsTabs {
      let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
      withAnimation(reduce ? nil : .easeInOut(duration: 0.2)) { showsTabs = shown }
    }
  }

  // MARK: The tabs

  @ViewBuilder
  private func run(
    _ tabs: [FlatTabItem], splits: FlatTabSplits, contexts: [SidebarID: OpenTabsTabContext],
    selected: FlatTabSlot?
  ) -> some View {
    let stretches = Stretch.of(tabs, splits)
    let ids = cells(of: stretches, splits)
    let landed = drag?.hasLanded(splits) ?? false
    let row = Row(
      splits: splits, contexts: contexts,
      maxTitle: TabStripMetrics.flatChipTitleCap(available: width, count: roomCount(stretches)),
      selected: selected,
      preview: drag.flatMap {
        $0.leftBar || landed ? nil : self.preview(of: $0, in: tabs.map(\.slot), splits: splits)
      },
      landed: landed, incoming: store.incomingPaneDrop,
      incomingPane: store.incomingQuickTerminalPane)
    HStack(spacing: tabSpacing) {
      ForEach(Array(stretches.enumerated()), id: \.element.cell) { index, stretch in
        let separated = showsSeparator(before: index, of: stretches, row)
        let caret = caret(at: index, of: stretches, row)
        switch stretch {
        case .tab(let item):
          chip(item, in: row, separated: separated, caret: caret).id(stretch.cell)
        case .group(let id, let items):
          group(id, items, in: row, separated: separated, caret: caret).id(stretch.cell)
        }
      }
      // A workroom dragged in from another window lands here, after every tab.
      if !tabs.isEmpty, store.incomingWorkroomDrop != nil {
        DropInsertionMark(vertical: true).frame(height: TabStripMetrics.chipHeight)
      }
    }
    // With no tabs on show it still takes a terminal let go in the title bar.
    .frame(minHeight: TabStripMetrics.chipHeight)
    .coordinateSpace(.named(Self.runSpace))
    .background {
      ViewAnchor { [places, store] in
        places.run = $0
        store.flatTabRun = $0
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Tabs")
    // Kept out of the drag's own state until one starts: a tab changes width with its program's
    // glyph, which must not re-run the bar.
    .onPreferenceChange(FlatTabFrameKey.self) { [places, layout, store] frames in
      MainActor.assumeIsolated {
        places.frames = frames
        store.flatTabFrames = frames
        layout.measured(frames.mapValues(\.width))
      }
    }
    .onChange(of: ids) { _, ids in
      // A tab that goes from under the pointer gets no hover exit, and a stale hover would keep the
      // window from dragging by its title bar.
      if let hovered, !ids.contains(hovered) { self.hovered = nil }
      if let cell = drag?.cell, !ids.contains(cell) {
        drag = nil
        paneDrag = nil
      }
      layout.keep(ids)
    }
  }

  /// How many tabs and names the titles share the row's room with. Not what is folded now: the titles
  /// would then change size with every fold, and push along the tabs that are closing up. With idle
  /// groups collapsed it is every name and the largest group's tabs; otherwise, all of them.
  private func roomCount(_ stretches: [Stretch]) -> Int {
    let grouped = stretches.map { stretch in
      if case .group(_, let items) = stretch { items.count } else { 0 }
    }
    let unfolded =
      store.tabGrouping.collapsesIdleGroups ? grouped.max() ?? 0 : grouped.reduce(0, +)
    return stretches.count + unfolded
  }

  /// What the row draws, left to right: each tab, and each group's name before its tabs, or alone
  /// while it is folded.
  private func cells(of stretches: [Stretch], _ splits: FlatTabSplits) -> [FlatTabCell] {
    stretches.flatMap { stretch -> [FlatTabCell] in
      guard case .group(let id, let items) = stretch, !splits.folded.contains(id) else {
        return [stretch.cell]
      }
      return [stretch.cell] + items.map { .tab($0.slot) }
    }
  }

  /// `caret`: where the line for a terminal dragged from elsewhere goes, as `DropCaret.after`.
  private func chip(
    _ item: FlatTabItem, in row: Row, separated: Bool, group: TargetID? = nil, caret: Bool?
  ) -> some View {
    let cell = FlatTabCell.tab(item.slot)
    return placed(
      FlatTabChip(
        item: item, isActive: item.slot == row.selected,
        isHovered: hovered == cell && drag == nil, isDragging: drag?.cell == cell,
        showLeadingSeparator: separated,
        splitNote: row.splits.spoken(item.slot), context: row.contexts[item.sid],
        maxTitle: row.maxTitle, choose: { click(item) }
      )
      .modifier(
        FlatCellInput(
          cell: cell, hovered: $hovered, layout: layout, click: { click(item) },
          dragged: { dragged(item, by: $0) }, letGo: { letGo(item, by: $0) })
      )
      .background {
        if row.preview?.target == cell {
          RoundedRectangle(cornerRadius: Radius.s).fill(tokens.panel)
        }
      }
      .overlay {
        if row.preview?.target == cell || (group == nil && row.takesDrop(item.sid)) {
          DropAccent(cornerRadius: Radius.s, isSoft: true)
        }
      }
      .modifier(DropCaret(after: caret, spacing: tabSpacing)),
      at: cell, in: row, group: group)
  }

  /// Whether a terminal dragged from elsewhere would land after (true) or before (false) `item`'s
  /// tab in its group. Nil when neither.
  private func caret(at item: FlatTabItem, _ row: Row) -> Bool? {
    guard case .tab(let tab, let sid, let after) = row.incoming, sid == item.sid,
      tab == item.tabID
    else { return nil }
    return after
  }

  /// `caret(at:)` for one let go in the space round the tabs: beside the stretch at `index`.
  private func caret(at index: Int, of stretches: [Stretch], _ row: Row) -> Bool? {
    guard case .titleBarGap(let before) = row.incoming else { return nil }
    guard let before else { return index == stretches.count - 1 ? true : nil }
    return stretches.firstIndex { $0.sid == before } == index ? false : nil
  }

  /// A group: its name, and, unfolded, its tabs, on one tray while it holds the selection or
  /// something of it is dragged, when the hairlines around it are hidden.
  private func group(
    _ id: TargetID, _ items: [FlatTabItem], in row: Row, separated: Bool, caret: Bool?
  ) -> some View {
    let cell = FlatTabCell.group(id)
    let isFolded = row.splits.folded.contains(id)
    let holdsDrag = items.contains { drag?.cell == .tab($0.slot) }
    // Let go on another group: its tabs go over, and its name with its tray goes.
    let isMerging = drag?.cell == cell && drag?.leaving != nil
    // The room tabs dragged in or out make or leave, which the row has yet to give them.
    let growth = row.preview?.resized[id] ?? 0
    let name = row.contexts[items[0].sid]?.spoken ?? items[0].target.title
    return placed(
      HStack(spacing: tabSpacing) {
        FlatGroupChip(
          items: items, name: name,
          presentation: store.workroomTabPresentation(sid: items[0].sid, target: items[0].target),
          isFolded: isFolded,
          selected: isFolded && row.active == cell ? row.selected : nil,
          isHovered: hovered == cell && drag == nil, isDragging: drag?.cell == cell,
          showLeadingSeparator: separated,
          isInWorkroomSplit: row.splits.workroom[items[0].slot] != nil
        )
        .opacity(isMerging ? 0 : 1)
        // At once, not with the slide of its tabs, or it fades across the other group's.
        .animation(nil, value: isMerging)
        .modifier(
          FlatCellInput(
            cell: cell, hovered: $hovered, layout: layout,
            click: { store.clickFlatGroup(id) },
            dragged: { dragged(group: items[0], by: $0) },
            letGo: { letGo(group: items[0], by: $0) })
        )
        if !isFolded {
          HStack(spacing: tabSpacing) {
            ForEach(items) { item in
              chip(item, in: row, separated: false, group: id, caret: self.caret(at: item, row))
                .background {
                  FlatGroupTabTarget(
                    cell: .tab(item.slot), name: item.slot == items[0].slot ? cell : nil,
                    layout: layout, spacing: tabSpacing)
                }
            }
          }
          .transition(
            .modifier(active: FlatTabReveal(shown: 0), identity: FlatTabReveal(shown: 1)))
        }
      }
      // Its tabs come and go where the name is as it slides, not where it will end up, when another
      // group folds or unfolds at the same time.
      .geometryGroup()
      .background {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(tokens.surface)
          .opacity(isTray(id, row) || (!isFolded && (holdsDrag || drag?.cell == cell)) ? 1 : 0)
          .opacity(isMerging ? 0 : 1)
          .animation(nil, value: isMerging)
          .padding(.trailing, -growth)
      }
      // Solid, or what it is dragged over, or what is dragged behind it, shows through the names.
      .background {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(tokens.panel)
          .opacity((drag?.cell == cell && !isMerging) || row.preview?.target == cell ? 1 : 0)
          .animation(nil, value: isMerging)
          .padding(.trailing, -growth)
      }
      .overlay {
        if row.preview?.target == cell || row.takesDrop(items[0].sid) {
          DropAccent(cornerRadius: 7, isSoft: true).padding(.trailing, -growth)
        }
      }
      .modifier(DropCaret(after: caret, spacing: tabSpacing))
      .accessibilityElement(children: .contain)
      .accessibilityLabel(name),
      at: cell, in: row, raised: holdsDrag)
  }

  /// `view` drawn where the drag puts it: `group`'s tab from where its group is drawn, which it takes
  /// off again at the group's own pace, or a dragged one would leave the pointer as its group slides.
  private func placed(
    _ view: some View, at cell: FlatTabCell, in row: Row, group: TargetID? = nil,
    raised: Bool = false
  ) -> some View {
    let isDragging = drag?.cell == cell && !row.landed
    let followsPointer = isDragging && drag?.leaving == nil
    let isInFront = row.preview?.isBehindTarget == true && row.preview?.target == cell
    let slides = !followsPointer && !row.landed && !reduceMotion
    let offsets = row.preview?.offsets
    let base = offsets?[cell] == nil ? 0 : group.flatMap { offsets?[.group($0)] } ?? 0
    let offsetX = offsets?[cell] ?? (isDragging ? drag?.translation : nil) ?? 0
    let slide = Animation.easeInOut(duration: 0.18)
    return
      view
      .offset(x: offsetX)
      .animation(slides ? slide : nil, value: offsetX)
      .offset(x: -base)
      .zIndex(isInFront ? 2 : isDragging || raised ? 1 : 0)
      .animation(row.landed || reduceMotion ? nil : slide, value: base)
  }

  /// Whether a hairline separates the stretch at `index` from the one before it: not beside a
  /// group's tray.
  private func showsSeparator(before index: Int, of stretches: [Stretch], _ row: Row) -> Bool {
    guard index > 0, drag == nil, !isTray(stretches[index - 1], row), !isTray(stretches[index], row)
    else { return false }
    return TabStripSeparators.between(
      lastCell(of: stretches[index - 1], row), stretches[index].cell, active: row.active,
      hovered: hovered)
  }

  private func isTray(_ stretch: Stretch, _ row: Row) -> Bool {
    if case .group(let id, _) = stretch { isTray(id, row) } else { false }
  }

  /// Whether group `id` is drawn on a tray: unfolded, with the selection among its tabs.
  private func isTray(_ id: TargetID, _ row: Row) -> Bool {
    guard let selected = row.selected else { return false }
    return row.splits.group[selected] == id && !row.splits.folded.contains(id)
  }

  /// What `stretch` ends with: an unfolded group's last tab.
  private func lastCell(of stretch: Stretch, _ row: Row) -> FlatTabCell {
    guard case .group(_, let items) = stretch, let last = items.last else { return stretch.cell }
    return row.splits.cell(of: last.slot)
  }

  /// Selects on the first click; a second soon after on the same tab keeps a preview open (#66).
  private func click(_ item: FlatTabItem) {
    let now = Date()
    store.selectFlatTab(item)
    if let last = lastClick, last.slot == item.slot,
      now.timeIntervalSince(last.at) < NSEvent.doubleClickInterval
    {
      if let tab = item.tabID { store.terminals.persist(tab, for: item.target) }
      lastClick = nil
    } else {
      lastClick = (item.slot, now)
    }
  }

  // MARK: Dragging

  private func preview(of drag: Drag, in ids: [FlatTabSlot], splits: FlatTabSplits)
    -> FlatTabReorder.Preview?
  {
    let reorder = FlatTabReorder(drag.cell, in: ids, splits: splits)
    let width: (FlatTabCell) -> CGFloat = { drag.widths[$0] ?? 0 }
    guard let landing = drag.landing else {
      return reorder?.preview(translation: drag.translation, width: width, spacing: tabSpacing)
    }
    return reorder?.preview(
      of: landing, landed: drag.leaving != nil, translation: drag.translation, width: width,
      spacing: tabSpacing)
  }

  /// How far along the row the pointer is, nil off the row (`Places.along`).
  private var pointerAlongBar: CGFloat? {
    places.along(NSEvent.mouseLocation, shown: store.flatTabsShown)
  }

  /// Where in the bar `cell`, `item` or the group it leads, would go, let go where the pointer is.
  private func landing(
    of cell: FlatTabCell, _ item: FlatTabItem, widths: [FlatTabCell: CGFloat]
  ) -> FlatTabReorder.Landing? {
    guard let x = pointerAlongBar else { return nil }
    let shown = store.flatTabs()
    return FlatTabReorder(cell, in: shown.map(\.slot), splits: store.flatTabSplits(shown))?
      .landing(
        at: x, width: { widths[$0] ?? 0 }, spacing: tabSpacing,
        takes: { store.canLandFlatTab(cell, of: item, $0) })
  }

  private func dragged(_ item: FlatTabItem, by value: DragGesture.Value) {
    moved(.tab(item.slot), item, by: value) { previewsDrop(of: item, at: value.location) }
  }

  /// The group `first` is the first tab of, dragged by its name.
  private func dragged(group first: FlatTabItem, by value: DragGesture.Value) {
    moved(.group(first.target.id), first, by: value) {
      previewsDrop(ofGroup: first, at: value.location)
    }
  }

  private func moved(
    _ cell: FlatTabCell, _ item: FlatTabItem, by value: DragGesture.Value, leavesBar: () -> Bool
  ) {
    var next = drag ?? Drag(cell: cell, widths: places.frames.mapValues(\.width), translation: 0)
    guard next.cell == cell, next.leaving == nil else { return }
    next.translation = value.translation.width
    // Off the bar's own row it is somewhere else, whether or not that takes it.
    next.leftBar = leavesBar() || pointerAlongBar == nil
    next.landing = next.leftBar ? nil : landing(of: cell, item, widths: next.widths)
    drag = next
  }

  /// Shows where `item` let go at `point` would go other than along the bar: a window of its own, a
  /// sidebar row, or a split of the panes under it. Whether it is over any of them.
  private func previewsDrop(of item: FlatTabItem, at point: CGPoint) -> Bool {
    let panes = store.terminals
    guard let id = item.tabID, let tab = panes.tab(id, for: item.target) else {
      // A workroom being created has no tab to move: only its pane, beside another.
      paneDrag = localize(point).map { WorkroomPaneDrag(sid: item.sid, location: $0) }
      return paneDrag != nil
    }
    let outside = isDragOutsideWindow(point)
    // Out of the window the Quick Terminal panel's tabs take it too (#652).
    let taken = store.paneDragMoved(id, of: item.target, to: NSEvent.mouseLocation, from: .flatTabs)
    if outside, !taken { panes.showDragOutside(tab) } else { panes.hideDragOutside() }
    guard !outside, !taken else {
      paneDrag = nil
      panes.contentDrop(for: item.target.id).preview = nil
      return true
    }
    // Over its own workroom's panes it splits them; over another's, the two workrooms.
    if store.onScreenTarget(forID: item.target.id) != nil,
      panes.dragTab(id, of: item.target, overContentAt: point)
    {
      paneDrag = nil
      return true
    }
    paneDrag = localize(point).map { WorkroomPaneDrag(sid: item.sid, location: $0) }
    return paneDrag != nil
  }

  /// `previewsDrop` for a whole group, which goes where its grouped tab would: another window or one
  /// of its own, a sidebar row, or beside the workroom on screen.
  private func previewsDrop(ofGroup first: FlatTabItem, at point: CGPoint) -> Bool {
    let taken = store.terminalDrag.moved(
      .entry(first.sid), from: .flatTabs, to: NSEvent.mouseLocation)
    if isDragOutsideWindow(point), !taken {
      paneDrag = nil
      WorkroomWindowDrag.update(
        store: store, sid: first.sid, target: first.target,
        width: drag?.widths[.group(first.target.id)] ?? 0)
      return true
    }
    WorkroomWindowDrag.cancel()
    paneDrag = taken ? nil : localize(point).map { WorkroomPaneDrag(sid: first.sid, location: $0) }
    return taken || paneDrag != nil
  }

  private func letGo(_ item: FlatTabItem, by value: DragGesture.Value) {
    letGo(.tab(item.slot), item, by: value) { drops(item, at: value.location) }
  }

  private func letGo(group first: FlatTabItem, by value: DragGesture.Value) {
    letGo(.group(first.target.id), first, by: value) { drops(group: first, at: value.location) }
  }

  private func letGo(
    _ cell: FlatTabCell, _ item: FlatTabItem, by value: DragGesture.Value, dropped: () -> Bool
  ) {
    // One let go before is still on its way.
    guard drag?.leaving == nil else { return }
    var last = drag ?? Drag(cell: cell, widths: places.frames.mapValues(\.width), translation: 0)
    paneDrag = nil
    let back = reduceMotion ? nil : Animation.easeInOut(duration: 0.2)
    if dropped() {
      drag = nil
      return
    }
    guard pointerAlongBar != nil else {
      withAnimation(back) { drag = nil }
      return
    }
    // From the gesture's own last distance and where the pointer is now, which a fast drag's last
    // change can fall short of.
    last.leftBar = false
    last.translation = value.translation.width
    last.landing = landing(of: cell, item, widths: last.widths)
    let shown = store.flatTabs()
    let splits = store.flatTabSplits(shown)
    switch last.landing {
    case .onto(.tab)?:
      // The user may be asked to name the group, so it doesn't wait there.
      withAnimation(back) { drag = nil }
      guard let landing = last.landing else { return }
      Task { await store.landFlatTab(cell, of: item, landing) }
    case let landing? where landing.movesTerminals(of: cell, in: splits):
      // It goes to its place, and then its terminals move, so that the row changes under tabs already
      // where they will be.
      last.leaving = Drag.Leaving(slot: item.slot, home: splits.group[item.slot])
      drag = last
      Task { @MainActor in
        if !reduceMotion { try? await Task.sleep(for: .milliseconds(180)) }
        let moved = await store.landFlatTab(cell, of: item, landing)
        withAnimation(moved ? nil : back) { drag = nil }
      }
    default:
      // The reorder and the drag's end in one animation, or the tab flicks back first.
      let order = preview(of: last, in: shown.map(\.slot), splits: splits)?.order
      withAnimation(back) {
        drag = nil
        if let order, order != shown.map(\.slot) { store.arrangeFlatTabs(order) }
      }
    }
  }

  /// Lets `item` go at `point` where something other than the bar takes it (`previewsDrop`).
  private func drops(_ item: FlatTabItem, at point: CGPoint) -> Bool {
    let panes = store.terminals
    if let id = item.tabID {
      panes.hideDragOutside()
      if store.paneDragEnded(id, of: item.target, at: NSEvent.mouseLocation, from: .flatTabs) {
        panes.contentDrop(for: item.target.id).preview = nil
        return true
      }
      if isDragOutsideWindow(point) {
        panes.contentDrop(for: item.target.id).preview = nil
        panes.dropOutside(id, for: item.target)
        return true
      }
      if store.onScreenTarget(forID: item.target.id) != nil,
        panes.dropTab(id, of: item.target, onContentAt: point)
      {
        return true
      }
    }
    guard let drop = dropTarget(point) else { return localize(point) != nil }
    store.splitWorkroom(
      droppingFlatTab: item, beside: drop.sid, edge: drop.edge, destinationRect: drop.rect)
    return true
  }

  /// Lets a whole group go at `point`, where something other than the bar takes it.
  private func drops(group first: FlatTabItem, at point: CGPoint) -> Bool {
    if store.terminalDrag.ended(at: NSEvent.mouseLocation) != .missed {
      WorkroomWindowDrag.cancel()
      return true
    }
    if isDragOutsideWindow(point) {
      WorkroomWindowDrag.end(store: store, sid: first.sid)
      return true
    }
    guard let drop = dropTarget(point) else { return localize(point) != nil }
    store.insertWorkroomSplit(
      first.sid, beside: drop.sid, edge: drop.edge, destinationRect: drop.rect)
    return true
  }
}

/// The line where a terminal dragged from elsewhere would land, in the gap before or after a tab.
private struct DropCaret: ViewModifier {
  /// After it, or before it. Nil shows none.
  let after: Bool?
  let spacing: CGFloat

  func body(content: Content) -> some View {
    content.overlay(alignment: after == true ? .trailing : .leading) {
      if let after {
        DropInsertionMark(vertical: true)
          .offset(x: after ? spacing / 2 + 1 : -spacing / 2 - 1)
      }
    }
  }
}

extension FlatTabReorder.Landing {
  /// Whether `cell` let go here changes whose its terminals are, rather than only its place.
  fileprivate func movesTerminals(of cell: FlatTabCell, in splits: FlatTabSplits) -> Bool {
    guard case .between = self else { return true }
    if case .tab(let slot) = cell { return splits.group[slot] != nil }
    return false
  }
}

/// A group's tabs as they fold and unfold: standing still, covered from their far end back to the
/// name, or uncovered the other way, by what comes after them closing up or making room.
private struct FlatTabReveal: ViewModifier {
  /// How much of them shows, from the name on.
  let shown: CGFloat
  /// About what the count adds to the folded name, which takes that much of the tabs' room.
  private static let countWidth: CGFloat = 26

  func body(content: Content) -> some View { content.clipShape(Uncovered(shown: shown)) }

  private struct Uncovered: Shape {
    var shown: CGFloat
    var animatableData: CGFloat {
      get { shown }
      set { shown = newValue }
    }

    func path(in rect: CGRect) -> Path {
      // All of them: nothing is cut, so that a tab can be dragged out of the row.
      guard shown < 1 else { return Path(rect.insetBy(dx: -10_000, dy: -10_000)) }
      let width = rect.width * shown - FlatTabReveal.countWidth * (1 - shown)
      return Path(
        CGRect(x: rect.minX, y: rect.minY, width: max(width, 0), height: rect.height))
    }
  }
}

/// What the bar scrolls to for a tab of a group. The first's takes in the group's name
/// before it, so that going there from further along the bar shows whose tab it is.
private struct FlatGroupTabTarget: View {
  let cell: FlatTabCell
  /// The group's name, for its first tab.
  let name: FlatTabCell?
  let layout: FlatTabLayout
  let spacing: CGFloat

  var body: some View {
    let lead = name.flatMap { layout.widths[$0] }.map { $0 + spacing } ?? 0
    // The id goes on what the padding widens, not on the padding, which stays the tab's width.
    Color.clear
      .id(cell)
      .padding(.leading, -lead)
      .allowsHitTesting(false)
  }
}

/// What the pointer does on a tab or a group's name in the row.
private struct FlatCellInput: ViewModifier {
  let cell: FlatTabCell
  @Binding var hovered: FlatTabCell?
  let layout: FlatTabLayout
  let click: () -> Void
  let dragged: (DragGesture.Value) -> Void
  let letGo: (DragGesture.Value) -> Void

  func body(content: Content) -> some View {
    content
      .background {
        GeometryReader { geo in
          Color.clear.preference(
            key: FlatTabFrameKey.self,
            value: [cell: geo.frame(in: .named(FlatTabBar.runSpace))])
        }
      }
      .onHover { inside in
        if inside { hovered = cell } else if hovered == cell { hovered = nil }
      }
      .onScrollVisibilityChange { [layout] visible in layout.show(cell, visible) }
      .onTapGesture(perform: click)
      // In .global space, as the strips': a .local drag would read the tab's own movement.
      .gesture(
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
          .onChanged(dragged)
          .onEnded(letGo)
      )
  }
}

/// How the flat tabs lie in their row. Observed, and read only by the leaves that draw from it, so a
/// scroll or a tab changing width re-runs those and not the bar.
@MainActor
@Observable
private final class FlatTabLayout {
  private(set) var widths: [FlatTabCell: CGFloat] = [:]
  /// The tabs and group names at least half on screen.
  private(set) var visible: Set<FlatTabCell> = []
  /// Whether the bar scrolls back to the selected tab once the fold under way has settled.
  @ObservationIgnored var keepsSelection = false

  func measured(_ widths: [FlatTabCell: CGFloat]) {
    if self.widths != widths { self.widths = widths }
  }

  func show(_ cell: FlatTabCell, _ isVisible: Bool) {
    if isVisible { visible.insert(cell) } else { visible.remove(cell) }
  }

  /// Forgets the tabs that have gone, which report no scroll out of view.
  func keep(_ cells: [FlatTabCell]) {
    let kept = visible.intersection(cells)
    if kept != visible { visible = kept }
  }
}

/// The terminal that has waited longest (#358) among the tabs scrolled off one end of the bar, as a
/// button there that shows it. A folded group's are where its name is, which shows their hand. A leaf
/// of its own: it reads every target's waiting terminals.
private struct FlatWaitingTab: View {
  let tabs: [FlatTabItem]
  let splits: FlatTabSplits
  let contexts: [SidebarID: OpenTabsTabContext]
  let layout: FlatTabLayout
  let trailing: Bool
  @EnvironmentObject private var store: AppStore

  var body: some View {
    if let item = hidden, let id = item.tabID, let tab = store.terminals.tab(id, for: item.target) {
      WaitingTabButton(
        tab: tab, edge: trailing ? "trailing" : "leading", place: contexts[item.sid]?.spoken
      ) { store.selectFlatTab(item) }
    }
  }

  private var hidden: FlatTabItem? {
    let visible = layout.visible
    // Nothing until the bar has said which tabs it shows.
    guard let first = tabs.firstIndex(where: { visible.contains(splits.cell(of: $0.slot)) }) else {
      return nil
    }
    var waiting: [TerminalTab.ID: Date] = [:]
    var seen: Set<SidebarID> = []
    for item in tabs where seen.insert(item.sid).inserted {
      for (tab, since) in store.terminals.blockedTabs(forTargetID: item.target.id) {
        waiting[tab] = since
      }
    }
    guard !waiting.isEmpty else { return nil }
    return tabs.enumerated().compactMap { index, item -> (item: FlatTabItem, since: Date)? in
      guard !visible.contains(splits.cell(of: item.slot)), (index > first) == trailing,
        let since = item.tabID.flatMap({ waiting[$0] })
      else { return nil }
      return (item, since)
    }
    .min { $0.since < $1.since }?.item
  }
}

/// One flat tab: the strip's own chip (`TerminalTabChip`), or a placeholder while its workroom is
/// being created. It reads its tab's record here, so a change to one tab redraws that tab.
private struct FlatTabChip: View {
  let item: FlatTabItem
  let isActive: Bool
  let isHovered: Bool
  let isDragging: Bool
  let showLeadingSeparator: Bool
  let splitNote: String?
  let context: OpenTabsTabContext?
  let maxTitle: CGFloat
  let choose: () -> Void

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var runCommand: RunCommandController
  @EnvironmentObject private var notifications: NotificationCenterStore
  @EnvironmentObject private var codingAgentManager: TerminalCodingAgentManager
  /// Each host's program-status link, for the tooltip's "Program status: …" line (#358).
  @ObservedObject private var programStatus = ProgramStatusMonitor.shared
  @State private var showsDiagnosis = false

  private var panes: TerminalPanes { store.terminals }

  var body: some View {
    Group {
      if let id = item.tabID {
        // Nothing once it has closed or moved away, while this fades out.
        if let tab = panes.tab(id, for: item.target) { chip(tab) }
      } else {
        CreatingFlatTab(
          item: item, isActive: isActive, isHovered: isHovered, isDragging: isDragging,
          showLeadingSeparator: showLeadingSeparator, maxTitle: maxTitle)
      }
    }
    // The tab is one element (`TerminalTabChip`), so what the mouse does on it is an action here.
    .accessibilityAction { choose() }
    .accessibilityActions {
      Button("Move Left") { store.stepFlatTab(.tab(item.slot), forward: false) }
      Button("Move Right") { store.stepFlatTab(.tab(item.slot), forward: true) }
    }
    // Reached by Tab with Keyboard navigation on in System Settings, as the buttons beside it are.
    .focusable(interactions: .activate)
    .onKeyPress(keys: [.return, .space]) { _ in
      choose()
      return .handled
    }
  }

  private func chip(_ tab: TerminalTab) -> some View {
    TerminalTabChip(
      tab: tab, isActive: isActive, isHovered: isHovered, isDragging: isDragging,
      hasActivity: notifications.count(tab: tab.id) > 0,
      runState: runCommand.runState(ofTab: tab.id, in: item.target.id),
      showLeadingSeparator: showLeadingSeparator,
      codingAgentBadge: codingAgentManager.banners[tab.id] != nil,
      onCodingAgentTap: { showsDiagnosis = true },
      statusLines: ProgramStatusPresentation.tooltipLines(
        for: tab, of: item.target, hosts: programStatus.hosts),
      isPoppedOut: panes.detachedTabIDs.contains(tab.id),
      hasUnsavedChanges: file(tab).map(FileDocuments.shared.isDirty) ?? false,
      disk: file(tab).flatMap { FileDocuments.shared.diskStates[$0] }, context: context,
      splitNote: splitNote, maxTitle: maxTitle
    ) {
      store.requestCloseTerminalTab(tab.id, for: item.target)
    }
    .popover(isPresented: $showsDiagnosis) {
      TabDiagnosisPopover(tabID: tab.id, target: item.target, panes: panes) {
        showsDiagnosis = false
      }
    }
    .tabChipContextMenu(tab: tab, target: item.target, host: store, panes: panes) {
      Divider()
      // Its workroom's own items, in a submenu named as the bar names it.
      Menu(context?.spoken ?? "Standalone Terminal") { FlatTabWorkroomItems(item: item) }
      Divider()
      ShowTitleBarTabsItem()
    }
  }

  private func file(_ tab: TerminalTab) -> FileDocuments.Key? {
    guard case .file(let descriptor) = tab.content else { return nil }
    return FileDocuments.Key(file: descriptor, in: item.target)
  }
}

/// The name of a workroom, a project root or a terminal group before its flat tabs. A click folds
/// them away behind it, and shows them again; its glyph turns into the chevron that says so under
/// the pointer, as its sidebar row's does. The glyph's colour says whether a workroom or root has
/// uncommitted changes, as on a grouped tab. Folded, it speaks for them: how many there are, whether
/// its run command runs, and whether one waits on you, works or has something unread. Which one has
/// the keyboard only VoiceOver says; its pane shows it.
///
/// A leaf that reads the group's status, so a busy terminal re-runs this and not the bar.
private struct FlatGroupChip: View {
  let items: [FlatTabItem]
  /// The whole of it, as VoiceOver and the tooltip say it.
  let name: String
  let presentation: WorkroomTabPresentation
  let isFolded: Bool
  /// The tab with the keyboard, while the group is folded over it.
  let selected: FlatTabSlot?
  let isHovered: Bool
  let isDragging: Bool
  let showLeadingSeparator: Bool
  let isInWorkroomSplit: Bool

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var notifications: NotificationCenterStore
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.themeTokens) private var tokens

  private static let maxName: CGFloat = 240

  private var sid: SidebarID { items[0].sid }
  private var target: TerminalTarget { items[0].target }

  var body: some View {
    let marks = store.workroomTabMarks(sid: sid, target: target)
    HStack(spacing: Spacing.s) {
      ZStack {
        Image(systemName: presentation.glyph)
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(VCSStatusPresentation.iconTint(status, tokens))
          .opacity(isHovered ? 0 : 1)
        SidebarDisclosureChevron(expanded: !isFolded, visible: isHovered)
      }
      .frame(width: 12)
      // The project, then the workroom, as `WorkroomTabTitle` has them, in the size and weight of a
      // tab's title (`TerminalTabChip`).
      HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
        Text(presentation.primaryLabel)
          .foregroundStyle(nameColor(unread: marks.hasUnread))
        if let workroom = presentation.workroomName {
          Text("/").foregroundStyle(.tertiary)
          Text(workroom)
            .foregroundStyle(selected == nil ? tokens.fgMuted : .primary)
        }
      }
      .font(.callout)
      .lineLimit(1)
      .truncationMode(.middle)
      .hugging(upTo: Self.maxName)
      if isFolded {
        Text("\(items.count)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(tokens.fgMuted)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(tokens.surface, in: Capsule())
          .fixedSize()
          // Out of the way before the first tab comes out from under it, and in once that has gone.
          .transition(
            .asymmetric(
              insertion: .opacity.animation(.easeOut(duration: 0.1).delay(0.18)),
              removal: .opacity.animation(.easeOut(duration: 0.05))))
        if marks.unsavedFiles > 0 { UnsavedDot(files: marks.unsavedFiles) }
        if let run = marks.run { WorkroomRunMark(run: run) }
        if marks.isWaiting {
          NeedsYouButton(count: marks.waitingCount, stale: marks.waitingStale, action: showWaiting)
            .fixedSize()
        } else {
          RunningSpinner.of(marks.busy)
        }
      }
    }
    .padding(.leading, 9)
    .padding(.trailing, isFolded ? 9 : 5)
    .frame(height: TabStripMetrics.chipHeight)
    .background {
      RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
        .fill(ThemeFill.tab(active: selected != nil, hovered: isHovered))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: isHovered)
    }
    .overlay {
      if selected != nil {
        RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
          .strokeBorder(tokens.fgDim, lineWidth: 1)
      }
    }
    .overlay(alignment: .leading) {
      if showLeadingSeparator {
        Rectangle().fill(tokens.border).frame(width: 1, height: 14).offset(x: -2.5)
      }
    }
    .contentShape(Rectangle())
    .opacity(isDragging ? 0.8 : 1)
    .help(tooltip)
    .contextMenu {
      Button(isFolded ? "Expand" : "Collapse") { store.toggleFlatGroup(target.id) }
      Divider()
      FlatTabWorkroomItems(item: items[0])
      Divider()
      ShowTitleBarTabsItem()
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(spoken(marks))
    .accessibilityValue(isFolded ? "collapsed" : "expanded")
    .accessibilityIdentifier(
      "flatTab.group.\(presentation.workroomName ?? presentation.primaryLabel)"
    )
    .accessibilityAddTraits(selected == nil ? .isButton : [.isButton, .isSelected])
    .accessibilityAction { click() }
    .accessibilityActions {
      if isFolded, marks.isWaiting, !marks.waitingStale {
        Button(ProgramStatusPresentation.showWaitingAction, action: showWaiting)
      }
      Button("Move Left") { store.stepFlatTab(.group(target.id), forward: false) }
      Button("Move Right") { store.stepFlatTab(.group(target.id), forward: true) }
    }
    .focusable(interactions: .activate)
    .onKeyPress(keys: [.return, .space]) { _ in
      click()
      return .handled
    }
  }

  private var selectedTab: TerminalTab? {
    guard case .tab(let id) = selected else { return nil }
    return store.terminals.tab(id, for: target)
  }

  private func nameColor(unread: Bool) -> Color {
    if isFolded, unread { return tokens.accent }
    return selected == nil ? tokens.fgMuted : .primary
  }

  private func click() { store.clickFlatGroup(target.id) }

  private func showWaiting() { store.showWaiting(inFlatGroup: target.id) }

  private var status: WorkroomStatus { store.vcsStatus.workroomStatuses[sid] ?? .unresolved }

  /// A root's branch, which its name doesn't say.
  private var branch: String? {
    guard case .root(let project) = sid else { return nil }
    return store.vcsStatus.rootPresentation(for: project).label
  }

  private var tooltip: String {
    var lines = [name]
    if let branch { lines.append("On \(branch)") }
    // A terminal group has no folder that is its own to show.
    if case .terminalGroup = target.id {} else { lines.append(target.path) }
    lines.append("\(isFolded ? "Show" : "Hide") its tabs")
    return lines.joined(separator: "\n")
  }

  private var kind: String {
    switch target.id {
    case .terminalGroup: "terminal group"
    case .root: "project root"
    case .workroom, .creation, .standalone: "workroom"
    }
  }

  private func spoken(_ marks: WorkroomTabMarks) -> String {
    var parts = [name, "\(kind), \(items.count) \(items.count == 1 ? "tab" : "tabs")"]
    if let branch { parts.append("on \(branch)") }
    let vcs = VCSStatusPresentation.accessibilityLabel(status)
    if !vcs.isEmpty { parts.append(vcs) }
    if isInWorkroomSplit { parts.append("in a workroom split") }
    // Unfolded, each tab says its own.
    guard isFolded else { return parts.joined(separator: ", ") }
    if let selectedTab, let title = store.terminals.untrackedTitle(ofTab: selectedTab.id) {
      parts.append("showing \(title)")
    }
    if marks.isWaiting {
      parts.append(
        ProgramStatusPresentation.waitingLabel(
          count: marks.waitingCount, stale: marks.waitingStale))
    }
    switch marks.run {
    case .running: parts.append("run command running")
    case .failed: parts.append("run command failed")
    case nil: break
    }
    if case .running = marks.busy { parts.append("busy") }
    if marks.reportedError { parts.append("a command reported an error") }
    if marks.hasUnread { parts.append("unread activity") }
    if marks.unsavedFiles > 0 {
      parts.append(UnsavedDot.tooltip(files: marks.unsavedFiles).lowercased())
    }
    return parts.joined(separator: ", ")
  }
}

/// What a flat tab's workroom offers: its grouped tab's menu, and, in a workroom split, the way out
/// of it that its pane's title bar has.
private struct FlatTabWorkroomItems: View {
  let item: FlatTabItem
  @EnvironmentObject private var store: AppStore

  var body: some View {
    let isSplit = store.workroomSplit(containing: item.sid) != nil
    WorkroomMenuAdapter(
      sid: item.sid, target: item.target,
      closeName: store.workroomTabPresentation(sid: item.sid, target: item.target).closeName,
      onRemoveFromSplit: isSplit ? { store.removeWorkroomSplitMember(item.sid) } : nil,
      style: .full)
  }
}

/// The bar's own item (`TitlebarContextMenu`), in a tab's menu too, since a tab covers its stretch.
private struct ShowTitleBarTabsItem: View {
  @Default(.showTitleBarTabs) private var showTitleBarTabs
  var body: some View { Toggle(TitleBarTabsToggle.title, isOn: $showTitleBarTabs) }
}

/// The tab of a workroom still being created, until its first terminal takes its place.
private struct CreatingFlatTab: View {
  let item: FlatTabItem
  let isActive: Bool
  let isHovered: Bool
  let isDragging: Bool
  let showLeadingSeparator: Bool
  let maxTitle: CGFloat
  @EnvironmentObject private var store: AppStore
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let presentation = store.workroomTabPresentation(sid: item.sid, target: item.target)
    HStack(spacing: Spacing.s) {
      Image(systemName: presentation.glyph)
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(tokens.fgMuted)
      if let reason = item.target.terminalUnavailability {
        WarningGlyph()
          .font(.system(size: 9))
          .help(reason.title)
      }
      Text(presentation.workroomName ?? "New workroom")
        .font(.callout)
        .foregroundStyle(isActive ? Color.primary : tokens.fgMuted)
        .lineLimit(1)
        .hugging(upTo: maxTitle)
      Text(presentation.primaryLabel)
        .font(.callout)
        .foregroundStyle(tokens.fgMuted)
        .lineLimit(1)
        .hugging(upTo: min(maxTitle, 110))
    }
    .padding(.horizontal, 10)
    .frame(height: TabStripMetrics.chipHeight)
    .background {
      RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
        .fill(ThemeFill.tab(active: isActive, hovered: isHovered))
    }
    .overlay {
      if isActive {
        RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
          .strokeBorder(tokens.fgDim, lineWidth: 1)
      }
    }
    .overlay(alignment: .leading) {
      if showLeadingSeparator {
        Rectangle().fill(tokens.border).frame(width: 1, height: 14).offset(x: -2.5)
      }
    }
    .contentShape(Rectangle())
    .help(item.target.path)
    .contextMenu {
      FlatTabWorkroomItems(item: item)
      Divider()
      ShowTitleBarTabsItem()
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(presentation.fullTitle), being created")
    .accessibilityIdentifier("flatTab.creating")
    .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    .opacity(isDragging ? 0.8 : 1)
  }
}

/// The frame in the row of each flat tab and group name: its width for the reorder math, and where a
/// right-click is.
private struct FlatTabFrameKey: PreferenceKey {
  static let defaultValue: [FlatTabCell: CGRect] = [:]
  static func reduce(
    value: inout [FlatTabCell: CGRect], nextValue: () -> [FlatTabCell: CGRect]
  ) {
    value.merge(nextValue()) { _, new in new }
  }
}
