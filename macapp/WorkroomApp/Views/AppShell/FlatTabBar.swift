import AppKit
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomVCS

/// The title bar's tabs with Group tabs by workroom at Never (#1005): every tab open in the
/// window in one row, whichever target it belongs to. `WorkroomTabBar` is its grouped
/// counterpart, and the strips above the panes go while this is shown.
///
/// It reads the tabs' order, splits and focus, never a tab's own title or status, which each tab
/// reads for itself (`FlatTabChip`), so a busy terminal re-runs its own tab and not the bar.
///
/// The tabs of a workroom, a project root or a terminal group stand together: a group, here. Nothing
/// marks one but a tray while a drag is over it. Each tab says whose it is, above its title
/// (`TwoLineTab`).
///
/// A tab dragged along it reorders among its group's, and past their ends moves its terminal into
/// another group or out on its own (`FlatTabReorder.landing`). A group's only tab takes the group
/// with it instead (`FlatTabSplits.moved(by:)`): past others, or onto the middle of another terminal
/// group, which makes the two one. Let go on the panes a tab splits them; out of the window it gets a
/// window of its own; on a sidebar row it moves there, as a strip's tab does.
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
  @State private var hovered: FlatTabSlot?
  @State private var drag: Drag?
  /// Where the bar and its tabs are, for telling a right-click on a tab from one beside it.
  @State private var places = Places()
  /// Which tabs are scrolled into view.
  @State private var layout = FlatTabLayout()
  /// The last tab clicked, so a second click soon after keeps a preview tab open, as on a strip.
  @State private var lastClick: (slot: FlatTabSlot, at: Date)?
  /// The tabs' width when one was closed with its ✕, which the rest don't grow from till the pointer
  /// leaves the bar, so that the next tab's ✕ comes under it.
  @State private var closingWidth: CGFloat?

  private let tabSpacing = Spacing.xs
  fileprivate static let runSpace = "flatTabRun"

  /// Measurements nothing renders from.
  private final class Places {
    weak var run: NSView?
    var frames: [FlatTabSlot: CGRect] = [:]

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

  /// A tab, or a group by its only tab, being dragged. The tabs keep their places while it is, and are
  /// only drawn elsewhere.
  private struct Drag {
    /// The tab under the pointer.
    let slot: FlatTabSlot
    /// What it takes along the bar, as it was when the drag started: a tab that opens or closes
    /// beside it meanwhile doesn't turn a move of its workroom into one of its terminal.
    let cell: FlatTabCell
    /// The tabs' width as the drag started, which they don't grow from till it ends, so that one
    /// closing meanwhile moves no other out from under the pointer.
    let width: CGFloat
    var translation: CGFloat
    /// It is over something other than the bar that takes it, so the bar opens no gap.
    var leftBar = false
    /// Where in the bar it would go, by where the pointer is.
    var landing: FlatTabReorder.Landing?
    /// Let go over `landing`, and going there: the group its tab was in, till the store has moved
    /// it.
    var leaving: Leaving?

    struct Leaving {
      let home: TargetID?
    }

    /// Whether the store has moved its terminals, so the row itself now shows them there.
    func hasLanded(_ splits: FlatTabSplits) -> Bool {
      guard let leaving else { return false }
      return splits.group[slot] != leaving.home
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

    /// Whether `cell` is it, or one of its tabs.
    func holds(_ cell: FlatTabCell) -> Bool {
      if self.cell == cell { return true }
      guard case .group(_, let items) = self, case .tab(let slot) = cell else { return false }
      return items.contains { $0.slot == slot }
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
    let tabWidth: CGFloat
    let selected: FlatTabSlot?
    /// The tabs with a divider after them.
    let divided: Set<FlatTabSlot>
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
  }

  var body: some View {
    #if DEBUG
      Self.bodyPasses += 1
    #endif
    let tabs = showsTabs ? store.flatTabs() : []
    let selected = store.selectedFlatTab
    let contexts = store.flatTabContexts(tabs)
    let splits = store.flatTabSplits(tabs)
    return OverflowingTabScroller(
      leadingInset: 8, spacing: tabSpacing, inlineLead: 0,
      scrollTarget: showsTabs ? selected : nil, scrollSuspended: drag != nil, alwaysPins: true,
      // The tabs coming back can start an overflow, and moves what was scrolled to.
      flipAnimation: settledShowsTabs == showsTabs || reduceMotion ? nil : .smooth(duration: 0.25)
    ) { room in
      run(tabs, splits: splits, contexts: contexts, selected: selected, room: room)
    } controls: {
      HStack(spacing: tabSpacing) {
        FlatWaitingTab(tabs: tabs, contexts: contexts, layout: layout, trailing: true)
        TitleBarButtons()
      }
      .fixedSize()
      .background { ViewAnchor { [store] in store.flatTabButtons = $0 } }
    }
    .onHover { inside in
      guard !inside, closingWidth != nil else { return }
      withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { closingWidth = nil }
    }
    .task(id: showsTabs) {
      guard settledShowsTabs != showsTabs else { return }
      try? await Task.sleep(for: .milliseconds(450))
      if !Task.isCancelled { settledShowsTabs = showsTabs }
    }
    .overlay(alignment: .leading) {
      FlatWaitingTab(tabs: tabs, contexts: contexts, layout: layout, trailing: false)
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
    selected: FlatTabSlot?, room: CGFloat
  ) -> some View {
    let stretches = Stretch.of(tabs, splits)
    let ids = tabs.map(\.slot)
    let landed = drag?.hasLanded(splits) ?? false
    let share = TabStripMetrics.flatTabWidth(room: room, count: tabs.count, spacing: tabSpacing)
    let tabWidth = min(share, drag?.width ?? share, closingWidth ?? share)
    let row = Row(
      splits: splits, contexts: contexts, tabWidth: tabWidth, selected: selected,
      divided: divided(ids, selected: selected),
      preview: drag.flatMap {
        guard !$0.leftBar, !landed else { return nil }
        return self.preview(of: $0, in: ids, splits: splits, tabWidth: tabWidth)
      },
      landed: landed, incoming: store.incomingPaneDrop,
      incomingPane: store.incomingQuickTerminalPane)
    HStack(spacing: tabSpacing) {
      ForEach(Array(stretches.enumerated()), id: \.element.cell) { index, stretch in
        let caret = caret(at: index, of: stretches, row)
        switch stretch {
        case .tab(let item): chip(item, in: row, caret: caret)
        case .group(let id, let items): group(id, items, in: row, caret: caret)
        }
      }
      // A workroom dragged in from another window lands here, after every tab.
      if !tabs.isEmpty, store.incomingWorkroomDrop != nil {
        DropInsertionMark(vertical: true).frame(height: TwoLineTab.height)
      }
    }
    // With no tabs on show it still takes a terminal let go in the title bar.
    .frame(minHeight: TwoLineTab.height)
    .coordinateSpace(.named(Self.runSpace))
    .background {
      ViewAnchor { [places, store] in
        places.run = $0
        store.flatTabRun = $0
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Tabs")
    // Kept out of the drag's own state until one starts: a tab moving must not re-run the bar.
    .onPreferenceChange(FlatTabFrameKey.self) { [places, store] frames in
      MainActor.assumeIsolated {
        places.frames = frames
        store.flatTabFrames = frames
      }
    }
    .onChange(of: ids) { _, ids in
      // A tab that goes from under the pointer gets no hover exit, and a stale hover would keep the
      // window from dragging by its title bar.
      if let hovered, !ids.contains(hovered) { self.hovered = nil }
      if let drag,
        !ids.contains(drag.slot) || !stretches.contains(where: { $0.holds(drag.cell) })
      {
        self.drag = nil
        paneDrag = nil
      }
      // Closed from the question about it, with the pointer there and not on the bar.
      if closingWidth != nil, pointerAlongBar == nil { closingWidth = nil }
      layout.keep(ids)
    }
  }

  /// The tabs with a divider after them: none during a drag.
  private func divided(_ ids: [FlatTabSlot], selected: FlatTabSlot?) -> Set<FlatTabSlot> {
    guard drag == nil else { return [] }
    let shown = ids.indices.filter {
      TabStripDividers.isShown(after: $0, of: ids, active: selected, hovered: hovered)
    }
    return Set(shown.map { ids[$0] })
  }

  /// `caret`: where the line for a terminal dragged from elsewhere goes, as `DropCaret.after`.
  private func chip(
    _ item: FlatTabItem, in row: Row, group: TargetID? = nil, caret: Bool?
  ) -> some View {
    let cell = FlatTabCell.tab(item.slot)
    let movedCell = row.splits.moved(by: item.slot)
    return placed(
      FlatTabChip(
        item: item, isActive: item.slot == row.selected,
        isHovered: hovered == item.slot && drag == nil, isDragging: drag?.slot == item.slot,
        splitNote: row.splits.spoken(item.slot), context: row.contexts[item.sid],
        width: row.tabWidth, movedCell: movedCell, group: group, choose: { click(item) },
        closing: { holdWidth(row.tabWidth, closing: item) }
      )
      .modifier(
        FlatTabInput(
          slot: item.slot, hovered: $hovered, layout: layout, click: { click(item) },
          dragged: { dragged(movedCell, item, by: $0, tabWidth: row.tabWidth) },
          letGo: { letGo(movedCell, item, by: $0, tabWidth: row.tabWidth) })
      )
      .tabDivider(row.divided.contains(item.slot), spacing: tabSpacing)
      .background {
        if row.preview?.target == cell {
          RoundedRectangle(cornerRadius: TabStripMetrics.titleBarTabRadius, style: .continuous)
            .fill(tokens.panel)
        }
      }
      .overlay {
        if row.preview?.target == cell || (group == nil && row.takesDrop(item.sid)) {
          DropAccent(cornerRadius: TabStripMetrics.titleBarTabRadius, isSoft: true)
        }
      }
      .modifier(DropCaret(after: caret, spacing: tabSpacing)),
      at: cell, in: row, group: group
    )
    // What the bar scrolls to.
    .id(item.slot)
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

  /// A group's tabs, on one tray while one of them is dragged within it, or another's is over it.
  private func group(
    _ id: TargetID, _ items: [FlatTabItem], in row: Row, caret: Bool?
  ) -> some View {
    let cell = FlatTabCell.group(id)
    let holdsDrag = items.contains { drag?.cell == .tab($0.slot) }
    // The room tabs dragged in or out make or leave, which the row has yet to give them.
    let growth = row.preview?.resized[id] ?? 0
    let isTarget = row.preview?.target == cell
    let tray = RoundedRectangle(
      cornerRadius: TabStripMetrics.titleBarTabRadius, style: .continuous)
    return placed(
      HStack(spacing: tabSpacing) {
        ForEach(items) { item in
          chip(item, in: row, group: id, caret: self.caret(at: item, row))
        }
      }
      .background {
        tray.fill(tokens.surface)
          .opacity(isTarget || (holdsDrag && growth >= 0) ? 1 : 0)
          .padding(.trailing, -growth)
      }
      // Solid, or what is dragged behind it shows through.
      .background {
        tray.fill(tokens.panel).opacity(isTarget ? 1 : 0).padding(.trailing, -growth)
      }
      .overlay {
        if isTarget || row.takesDrop(items[0].sid) {
          DropAccent(cornerRadius: TabStripMetrics.titleBarTabRadius, isSoft: true)
            .padding(.trailing, -growth)
        }
      }
      .modifier(DropCaret(after: caret, spacing: tabSpacing)),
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

  /// Keeps the tabs at `width` once `item` has closed under the pointer. Not for the last tab: none
  /// comes after it, and growing brings the new last one's ✕ to the same end.
  private func holdWidth(_ width: CGFloat, closing item: FlatTabItem) {
    let isLast = store.flatTabs().last?.slot == item.slot
    closingWidth = isLast || pointerAlongBar == nil ? nil : width
  }

  // MARK: Dragging

  private func preview(
    of drag: Drag, in ids: [FlatTabSlot], splits: FlatTabSplits, tabWidth: CGFloat
  ) -> FlatTabReorder.Preview? {
    let reorder = FlatTabReorder(drag.cell, in: ids, splits: splits)
    let width: (FlatTabSlot) -> CGFloat = { _ in tabWidth }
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

  /// Where in the bar `cell`, `item` or the group it is all of, would go, let go where the pointer is.
  private func landing(
    of cell: FlatTabCell, _ item: FlatTabItem, tabWidth: CGFloat
  ) -> FlatTabReorder.Landing? {
    guard let x = pointerAlongBar else { return nil }
    let shown = store.flatTabs()
    return FlatTabReorder(cell, in: shown.map(\.slot), splits: store.flatTabSplits(shown))?
      .landing(
        at: x, width: { _ in tabWidth }, spacing: tabSpacing,
        takes: { store.canLandFlatTab(cell, of: item, $0) })
  }

  /// `item` dragged, which along the bar moves `cell`, or what it moved when the drag started.
  /// `tabWidth` is the tabs' as they are drawn now.
  private func dragged(
    _ cell: FlatTabCell, _ item: FlatTabItem, by value: DragGesture.Value, tabWidth: CGFloat
  ) {
    var next = drag ?? Drag(slot: item.slot, cell: cell, width: tabWidth, translation: 0)
    guard next.slot == item.slot, next.leaving == nil else { return }
    next.translation = value.translation.width
    // Off the bar's own row it is somewhere else, whether or not that takes it.
    next.leftBar = previewsDrop(of: item, at: value.location) || pointerAlongBar == nil
    next.landing = next.leftBar ? nil : landing(of: next.cell, item, tabWidth: tabWidth)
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

  private func letGo(
    _ movedCell: FlatTabCell, _ item: FlatTabItem, by value: DragGesture.Value, tabWidth: CGFloat
  ) {
    // One let go before is still on its way.
    guard drag?.leaving == nil else { return }
    var last = drag ?? Drag(slot: item.slot, cell: movedCell, width: tabWidth, translation: 0)
    let cell = last.cell
    paneDrag = nil
    let back = reduceMotion ? nil : Animation.easeInOut(duration: 0.2)
    if drops(item, at: value.location) {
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
    last.landing = landing(of: cell, item, tabWidth: tabWidth)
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
      last.leaving = Drag.Leaving(home: splits.group[item.slot])
      drag = last
      Task { @MainActor in
        if !reduceMotion { try? await Task.sleep(for: .milliseconds(180)) }
        let moved = await store.landFlatTab(cell, of: item, landing)
        withAnimation(moved ? nil : back) { drag = nil }
      }
    default:
      // The reorder and the drag's end in one animation, or the tab flicks back first.
      let order =
        preview(of: last, in: shown.map(\.slot), splits: splits, tabWidth: tabWidth)?.order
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

/// What the pointer does on a tab in the row.
private struct FlatTabInput: ViewModifier {
  let slot: FlatTabSlot
  @Binding var hovered: FlatTabSlot?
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
            value: [slot: geo.frame(in: .named(FlatTabBar.runSpace))])
        }
      }
      .onHover { inside in
        if inside { hovered = slot } else if hovered == slot { hovered = nil }
      }
      .onScrollVisibilityChange { [layout] visible in layout.show(slot, visible) }
      .onTapGesture(perform: click)
      // In .global space, as the strips': a .local drag would read the tab's own movement.
      .gesture(
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
          .onChanged(dragged)
          .onEnded(letGo)
      )
  }
}

/// Which flat tabs are scrolled into view. Observed, and read only by the leaves that draw from it, so
/// a scroll re-runs those and not the bar.
@MainActor
@Observable
private final class FlatTabLayout {
  /// The tabs at least half on screen.
  private(set) var visible: Set<FlatTabSlot> = []

  func show(_ slot: FlatTabSlot, _ isVisible: Bool) {
    if isVisible { visible.insert(slot) } else { visible.remove(slot) }
  }

  /// Forgets the tabs that have gone, which report no scroll out of view.
  func keep(_ slots: [FlatTabSlot]) {
    let kept = visible.intersection(slots)
    if kept != visible { visible = kept }
  }
}

/// The terminal that has waited longest (#358) among the tabs scrolled off one end of the bar, as a
/// button there that shows it. A leaf of its own: it reads every target's waiting terminals.
private struct FlatWaitingTab: View {
  let tabs: [FlatTabItem]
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
    guard let first = tabs.firstIndex(where: { visible.contains($0.slot) }) else { return nil }
    var waiting: [TerminalTab.ID: Date] = [:]
    var seen: Set<SidebarID> = []
    for item in tabs where seen.insert(item.sid).inserted {
      for (tab, since) in store.terminals.blockedTabs(forTargetID: item.target.id) {
        waiting[tab] = since
      }
    }
    guard !waiting.isEmpty else { return nil }
    return tabs.enumerated().compactMap { index, item -> (item: FlatTabItem, since: Date)? in
      guard !visible.contains(item.slot), (index > first) == trailing,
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
  let splitNote: String?
  let context: OpenTabsTabContext?
  let width: CGFloat
  /// What a move along the bar takes: this tab, or its group, which it is all of.
  let movedCell: FlatTabCell
  /// The group it is in, if any.
  let group: TargetID?
  let choose: () -> Void
  /// Called as it is about to close, or to ask whether to.
  let closing: () -> Void

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var runCommand: RunCommandController
  @EnvironmentObject private var notifications: NotificationCenterStore
  @EnvironmentObject private var codingAgentManager: TerminalCodingAgentManager
  /// Each host's program-status link, for the tooltip's "Program status: …" line (#358).
  @ObservedObject private var programStatus = ProgramStatusMonitor.shared
  @State private var showsDiagnosis = false

  private var panes: TerminalPanes { store.terminals }

  /// Whose it is and how that repository is, as its grouped tab says.
  private var twoLine: TwoLineTab {
    guard let context else { return TwoLineTab(width: width) }
    // Nothing before its first read, and nothing ever for a terminal group, which has no repository.
    let status = store.vcsStatus.workroomStatuses[item.sid].flatMap {
      $0 == .unresolved ? nil : VCSStatusPresentation.dot($0)
    }
    var notes: [String] = []
    if case .root(let project) = item.sid, store.vcsStatus.rootRefs[project] != nil {
      notes.append("On \(store.vcsStatus.rootPresentation(for: project).label)")
    }
    if let said = status?.accessibility {
      notes.append(said.prefix(1).uppercased() + said.dropFirst())
    }
    return TwoLineTab(width: width, place: context, status: status, notes: notes)
  }

  var body: some View {
    Group {
      if let id = item.tabID {
        // Nothing once it has closed or moved away, while this fades out.
        if let tab = panes.tab(id, for: item.target) { chip(tab) }
      } else {
        CreatingFlatTab(
          item: item, isActive: isActive, isHovered: isHovered, isDragging: isDragging,
          width: width)
      }
    }
    // The tab is one element (`TerminalTabChip`), so what the mouse does on it is an action here.
    .accessibilityAction { choose() }
    .accessibilityActions {
      Button("Move Left") { store.stepFlatTab(movedCell, forward: false) }
      Button("Move Right") { store.stepFlatTab(movedCell, forward: true) }
      // Nothing in the bar stands for all of a group with more tabs, and the sidebar's way to move
      // one is a drag.
      if let group, movedCell != .group(group) {
        Button("Move \(groupKind) Left") { store.stepFlatTab(.group(group), forward: false) }
        Button("Move \(groupKind) Right") { store.stepFlatTab(.group(group), forward: true) }
      }
    }
    // Reached by Tab with Keyboard navigation on in System Settings, as the buttons beside it are.
    .focusable(interactions: .activate)
    .onKeyPress(keys: [.return, .space]) { _ in
      choose()
      return .handled
    }
  }

  private var groupKind: String {
    switch item.sid {
    case .terminalGroup: "Terminal Group"
    case .root: "Project Root"
    default: "Workroom"
    }
  }

  private func chip(_ tab: TerminalTab) -> some View {
    TerminalTabChip(
      tab: tab, isActive: isActive, isHovered: isHovered, isDragging: isDragging,
      hasActivity: notifications.count(tab: tab.id) > 0,
      runState: runCommand.runState(ofTab: tab.id, in: item.target.id),
      codingAgentBadge: codingAgentManager.banners[tab.id] != nil,
      onCodingAgentTap: { showsDiagnosis = true },
      statusLines: ProgramStatusPresentation.tooltipLines(
        for: tab, of: item.target, hosts: programStatus.hosts),
      isPoppedOut: panes.detachedTabIDs.contains(tab.id),
      hasUnsavedChanges: file(tab).map(FileDocuments.shared.isDirty) ?? false,
      disk: file(tab).flatMap { FileDocuments.shared.diskStates[$0] }, twoLine: twoLine,
      splitNote: splitNote
    ) {
      closing()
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
  let width: CGFloat
  @EnvironmentObject private var store: AppStore
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let presentation = store.workroomTabPresentation(sid: item.sid, target: item.target)
    let twoLine = TwoLineTab(
      width: width,
      place: OpenTabsTabContext(project: nil, name: .text(presentation.primaryLabel)))
    TwoLineTabLayout(tab: twoLine, isActive: isActive, isHovered: isHovered) {
      Image(systemName: presentation.glyph)
        .font(.system(size: TwoLineTab.symbolSize, weight: .semibold))
        .foregroundStyle(tokens.fgMuted)
    } title: {
      Text(presentation.workroomName ?? "New workroom")
        .font(.subheadline)
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.middle)
    } marks: {
      if let reason = item.target.terminalUnavailability {
        WarningGlyph()
          .font(.system(size: 9))
          .help(reason.title)
      }
    }
    .background {
      RoundedRectangle(cornerRadius: TabStripMetrics.titleBarTabRadius, style: .continuous)
        .fill(ThemeFill.tab(active: isActive, hovered: isHovered))
    }
    .overlay {
      if isActive {
        RoundedRectangle(cornerRadius: TabStripMetrics.titleBarTabRadius, style: .continuous)
          .strokeBorder(tokens.fgDim, lineWidth: 1)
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

/// The frame in the row of each flat tab, for where a right-click is and what is let go on them.
private struct FlatTabFrameKey: PreferenceKey {
  static let defaultValue: [FlatTabSlot: CGRect] = [:]
  static func reduce(
    value: inout [FlatTabSlot: CGRect], nextValue: () -> [FlatTabSlot: CGRect]
  ) {
    value.merge(nextValue()) { _, new in new }
  }
}
