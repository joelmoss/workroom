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
/// Each tab stands on its own, and says whose it is above its title (`TwoLineTab`).
///
/// A tab dragged along it goes anywhere in it (`FlatTabReorder.index`) and stays whose it is: one
/// dragged over another goes past. Let go on the panes a tab splits them; out of the window it gets a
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

  /// A tab being dragged. The tabs keep their places while it is, and are only drawn elsewhere.
  private struct Drag {
    let slot: FlatTabSlot
    /// The tabs' width as the drag started, which they don't grow from till it ends, so that one
    /// closing meanwhile moves no other out from under the pointer.
    let width: CGFloat
    var translation: CGFloat
    /// The index it would take in the bar, by where the pointer is. Nil off the bar, or over something
    /// else that takes it, when the bar opens no gap.
    var landing: Int?
  }

  /// What one pass of the row draws its tabs from.
  private struct Row {
    let splits: FlatTabSplits
    let contexts: [SidebarID: OpenTabsTabContext]
    let tabWidth: CGFloat
    let selected: FlatTabSlot?
    /// The tabs with a divider after them.
    let divided: Set<FlatTabSlot>
    /// The dragged tab's own index, and the one it would take.
    let move: (from: Int, to: Int)?
    /// Where a terminal dragged from elsewhere would go.
    let incoming: PaneDropZone?
    /// The workroom a Quick Terminal pane dragged here would join, whose tabs say so.
    let incomingPane: SidebarID?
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
    let ids = tabs.map(\.slot)
    let share = TabStripMetrics.flatTabWidth(room: room, count: tabs.count, spacing: tabSpacing)
    let tabWidth = min(share, drag?.width ?? share, closingWidth ?? share)
    let row = Row(
      splits: splits, contexts: contexts, tabWidth: tabWidth, selected: selected,
      divided: divided(ids, selected: selected),
      move: drag.flatMap { drag in
        guard let landing = drag.landing, let from = ids.firstIndex(of: drag.slot) else {
          return nil
        }
        // A tab may have closed since the pointer last moved.
        return (from, min(landing, ids.count - 1))
      },
      incoming: store.incomingPaneDrop, incomingPane: store.incomingQuickTerminalPane)
    HStack(spacing: tabSpacing) {
      ForEach(Array(tabs.enumerated()), id: \.element.slot) { index, item in
        chip(item, at: index, in: row, caret: caret(at: index, of: ids, row))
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
      if let drag, !ids.contains(drag.slot) {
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
    _ item: FlatTabItem, at index: Int, in row: Row, caret: Bool?
  ) -> some View {
    let isDragging = drag?.slot == item.slot
    let pitch = row.tabWidth + tabSpacing
    let offset = offset(at: index, in: row, isDragging: isDragging)
    return FlatTabChip(
      item: item, isActive: item.slot == row.selected,
      isHovered: hovered == item.slot && drag == nil, isDragging: isDragging,
      splitNote: row.splits.spoken(item.slot), context: row.contexts[item.sid],
      width: row.tabWidth, choose: { click(item) },
      closing: { holdWidth(row.tabWidth, closing: item) }
    )
    .modifier(
      FlatTabInput(
        slot: item.slot, hovered: $hovered, layout: layout, click: { click(item) },
        dragged: { dragged(item, by: $0, tabWidth: row.tabWidth) },
        letGo: { letGo(item, by: $0, tabWidth: row.tabWidth) })
    )
    .tabDivider(row.divided.contains(item.slot), spacing: tabSpacing)
    .overlay {
      if row.incomingPane == item.sid {
        DropAccent(cornerRadius: TabStripMetrics.titleBarTabRadius, isSoft: true)
      }
    }
    .modifier(DropCaret(after: caret, spacing: tabSpacing))
    // No further than the row's start.
    .offset(x: isDragging ? max(offset, -CGFloat(index) * pitch) : offset)
    // The dragged one follows the pointer; the others slide to open its gap.
    .animation(isDragging || reduceMotion ? nil : .easeInOut(duration: 0.18), value: offset)
    .zIndex(isDragging ? 1 : 0)
    // What the bar scrolls to.
    .id(item.slot)
  }

  /// How far the tab at `index` is drawn from its place.
  private func offset(at index: Int, in row: Row, isDragging: Bool) -> CGFloat {
    if isDragging { return drag?.translation ?? 0 }
    guard let move = row.move else { return 0 }
    return FlatTabReorder.offset(
      of: index, dragged: move.from, landing: move.to, pitch: row.tabWidth + tabSpacing)
  }

  /// Whether a terminal dragged from elsewhere would land after (true) or before (false) the tab at
  /// `index`. Nil when neither.
  private func caret(at index: Int, of ids: [FlatTabSlot], _ row: Row) -> Bool? {
    guard case .flatTabGap(let before) = row.incoming else { return nil }
    guard let before else { return index == ids.count - 1 ? true : nil }
    return ids[index] == before ? false : nil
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

  /// How far along the row the pointer is, nil off the row (`Places.along`).
  private var pointerAlongBar: CGFloat? {
    places.along(NSEvent.mouseLocation, shown: store.flatTabsShown)
  }

  /// The index `item` would take in the bar, let go where the pointer is. Nil off the row.
  private func landing(of item: FlatTabItem, tabWidth: CGFloat) -> Int? {
    let shown = store.flatTabs()
    guard let x = pointerAlongBar, let from = shown.firstIndex(where: { $0.slot == item.slot })
    else { return nil }
    return FlatTabReorder.index(
      at: x, of: from, count: shown.count, width: tabWidth, pitch: tabWidth + tabSpacing)
  }

  /// `item` dragged. `tabWidth` is the tabs' as they are drawn now.
  private func dragged(_ item: FlatTabItem, by value: DragGesture.Value, tabWidth: CGFloat) {
    var next = drag ?? Drag(slot: item.slot, width: tabWidth, translation: 0)
    guard next.slot == item.slot else { return }
    next.translation = value.translation.width
    next.landing =
      previewsDrop(of: item, at: value.location) ? nil : landing(of: item, tabWidth: tabWidth)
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

  private func letGo(_ item: FlatTabItem, by value: DragGesture.Value, tabWidth: CGFloat) {
    paneDrag = nil
    if drops(item, at: value.location) {
      drag = nil
      return
    }
    // From where the pointer is now, which a fast drag's last change can fall short of.
    let landing = landing(of: item, tabWidth: tabWidth)
    // The reorder and the drag's end in one animation, or the tab flicks back first.
    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
      drag = nil
      if let landing { store.moveFlatTab(item.slot, toIndex: landing) }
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
      Button("Move Left") { store.stepFlatTab(item.slot, forward: false) }
      Button("Move Right") { store.stepFlatTab(item.slot, forward: true) }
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
