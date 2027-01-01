import AppKit
import WorkroomDomain

/// Flat tabs in a window (#1005): every tab in one title-bar row, each free to stand anywhere in it,
/// in an order of the window's own (`flatTabOrder`). The tabs, splits and focus stay each target's
/// (`TerminalPanes`), so moving a tab along the bar never changes whose it is.
extension AppStore {
  /// Whether this window shows flat tabs, rather than a tab per workroom.
  var showsFlatTabs: Bool { !tabGrouping.groupsByWorkroom }

  // MARK: What the bar shows

  /// The window's tabs, left to right, with a placeholder for each workroom being created. Reads
  /// each target's layout and no tab's record, so a title or status change re-runs nothing that
  /// reads only this.
  func flatTabs() -> [FlatTabItem] {
    var items: [FlatTabSlot: FlatTabItem] = [:]
    let held = displayedWorkroomTargets(observingTitles: false).map { sid, target in
      let held = heldFlatTabs(of: target.id)
      // Only a workroom being created is shown with no tab.
      let slots = held.tabs.isEmpty ? [.creating(target.id)] : held.tabs.map(FlatTabSlot.tab)
      for slot in slots { items[slot] = FlatTabItem(slot: slot, sid: sid, target: target) }
      return held
    }
    return flatTabOrder.naming(held).slots.compactMap { items[$0] }
  }

  private func heldFlatTabs(of id: TargetID) -> FlatTabOrder.Target {
    FlatTabOrder.Target(id: id, tabs: terminals.displayedTabIDs(forTargetID: id))
  }

  /// `flatTabOrder` with a place for every tab here now. As it is in a window that has shown no flat
  /// tabs, which start from the grouped order when it does.
  var currentFlatTabOrder: FlatTabOrder {
    guard showsFlatTabs || !flatTabOrder.slots.isEmpty else { return flatTabOrder }
    return flatTabOrder.naming(
      displayedWorkroomTargets(observingTitles: false).map { heldFlatTabs(of: $0.target.id) })
  }

  /// Writes the order down as it stands. Run before each change to what it is read with
  /// (`commitWorkroomTabOrder`, `arrangeWorkroomTabs`), so that the change is the only thing the next
  /// read has to place, and moves no other tab.
  func commitFlatTabOrder() {
    let current = currentFlatTabOrder
    if flatTabOrder != current { flatTabOrder = current }
  }

  /// Forgets the places of closed tabs but `closing`, just closed, one of which a restarted run tab
  /// may be about to take, and of workrooms whose creation came to nothing.
  func pruneFlatTabs(closing: [TerminalTab.ID]) {
    let kept = flatTabOrder.slots.filter { slot in
      switch slot {
      case .tab(let id):
        closing.contains(id) || TerminalTabs.shared.untrackedRecord(id) != nil
      case .creating(let id): terminalTarget(forID: id) != nil || lifecycle.isCreationBlocking(id)
      case .saved: true
      }
    }
    if kept.count != flatTabOrder.slots.count { flatTabOrder.slots = kept }
  }

  /// The flat tab on screen with the keyboard: the selected target's focused tab, or its
  /// placeholder while it is being created. Nil for a selected target with no tabs.
  var selectedFlatTab: FlatTabSlot? {
    guard let sid = selectedTargetID, let target = target(for: sid, observingTitle: false)
    else { return nil }
    if let tab = terminals.focusedTabID(forTargetID: target.id) { return .tab(tab) }
    return lifecycle.isCreationBlocking(target.id) ? .creating(target.id) : nil
  }

  /// What each of `items`' targets is called on its tabs, above their titles, as its grouped tab is:
  /// a workroom's project and name, a root's project or a group's name. A standalone terminal's tab
  /// says nothing more than its title.
  func flatTabContexts(_ items: [FlatTabItem]) -> [SidebarID: OpenTabsTabContext] {
    flatTabContexts(of: items.map { ($0.sid, $0.target) })
  }

  private func flatTabContexts(of targets: [(sid: SidebarID, target: TerminalTarget)])
    -> [SidebarID: OpenTabsTabContext]
  {
    var names: [SidebarID: OpenTabsTabContext] = [:]
    // A standalone terminal's presentation reads its live title, so it isn't asked for one.
    for (sid, target) in targets where names[sid] == nil && target.id.namesFlatTabs {
      let tab = workroomTabPresentation(sid: sid, target: target)
      names[sid] = OpenTabsTabContext(
        project: tab.workroomName == nil ? nil : tab.primaryLabel,
        name: .text(tab.workroomName ?? tab.primaryLabel))
    }
    return names
  }

  /// Which of `items` are split together, for what VoiceOver says of them.
  func flatTabSplits(_ items: [FlatTabItem]) -> FlatTabSplits {
    var splits = FlatTabSplits()
    let workroomSplitOf = workroomSplitGroupIndices()
    var terminalSplitOf: [TerminalTab.ID: Int] = [:]
    var seen: Set<SidebarID> = []
    var count = 0
    for item in items {
      if seen.insert(item.sid).inserted {
        for group in terminals.splitGroups(item.target.id).groups {
          for tab in group.tabIDs { terminalSplitOf[tab] = count }
          count += 1
        }
      }
      splits.workroom[item.slot] = workroomSplitOf[item.sid]
      splits.terminal[item.slot] = item.tabID.flatMap { terminalSplitOf[$0] }
    }
    return splits
  }

  /// What `target` is called where an action on its tabs has to say whose they are: the name on its
  /// flat tabs. Nil with grouped tabs, whose strips hold one target's, and for a standalone
  /// terminal, whose tab has none. Every tab's menu asks, each time the tab is drawn, so it reads no
  /// other target.
  func tabScopeName(for target: TerminalTarget) -> String? {
    guard showsFlatTabs, let sid = target.id.sidebarID else { return nil }
    return flatTabContexts(of: [(sid, target)])[sid]?.spoken
  }

  /// What shows of the row of flat tabs, in the row's own space: with more tabs than fit, the rest
  /// is clipped, or lies under the buttons.
  var flatTabsShown: CGRect {
    guard let run = flatTabRun else { return .zero }
    var shown = run.visibleRect
    if let buttons = flatTabButtons, buttons.window === run.window {
      let end = min(shown.maxX, run.convert(buttons.bounds, from: buttons).minX)
      shown.size.width = max(end - shown.minX, 0)
    }
    return shown
  }

  /// Whose flat tab is under `screenPoint`; nil for one scrolled out of sight there. Only for a pane
  /// from the Quick Terminal's panel, which has no tab here to place and joins a workroom.
  func flatTabTarget(at screenPoint: CGPoint) -> SidebarID? {
    guard showsFlatTabs, let run = flatTabRun, let window = run.window else { return nil }
    let row = window.convertToScreen(run.convert(run.bounds, to: nil))
    let point = CGPoint(x: screenPoint.x - row.minX, y: row.maxY - screenPoint.y)
    let shown = flatTabsShown
    guard (shown.minX...shown.maxX).contains(point.x),
      let slot = flatTabFrames.first(where: { $0.value.contains(point) })?.key
    else { return nil }
    return flatTabs().first { $0.slot == slot }?.sid
  }

  /// Where a terminal dragged from anywhere but the flat tabs themselves can be let go among them, in
  /// `window`: between any two, for its tab to stand there. All of the title bar takes it, above,
  /// below and beside the tabs too, or a pane let go just off them would be one dragged out of its
  /// split. Tabs scrolled out of sight take nothing.
  func flatTabDropZone(in window: NSWindow) -> TerminalDragSession.Zone? {
    guard showsFlatTabs, let run = flatTabRun, run.window === window else { return nil }
    let row = window.convertToScreen(run.convert(run.bounds, to: nil))
    let shown = flatTabsShown
    // Those out of sight past the end count as at the window's edge, so that one let go over the
    // buttons goes before them, where the row was cut off.
    let edge = window.frame.maxX
    let tabs = flatTabs().compactMap { item -> (slot: FlatTabSlot, middle: CGFloat)? in
      guard let frame = flatTabFrames[item.slot], frame.maxX > shown.minX else { return nil }
      return (item.slot, frame.minX < shown.maxX ? row.minX + frame.midX : edge)
    }
    return .init(
      zone: .flatTabGap(before: nil),
      rect: WorkroomTitlebar.rect(in: window.frame, from: window.frame.minX, to: edge),
      flatTabs: tabs)
  }

  // MARK: Choosing and moving

  /// Go to a flat tab: its target and it, as one step in the navigation history.
  func selectFlatTab(_ item: FlatTabItem) {
    switch item.slot {
    case .tab(let id): revealTerminal(id, at: item.sid)
    case .creating, .saved: selectWorkroomTab(item.sid)
    }
  }

  /// The next flat tab, or the one before, wrapping at the ends (⌥⌘→ and ⌥⌘←). From a workroom with
  /// no tab it comes in at the end the arrow points to, as `cycleWorkroomTab` does. Whether it moved.
  func cycleFlatTab(forward: Bool) -> Bool {
    let shown = flatTabs()
    guard !shown.isEmpty else { return false }
    guard let current = shown.firstIndex(where: { $0.slot == selectedFlatTab }) else {
      selectFlatTab(forward ? shown[shown.count - 1] : shown[0])
      return true
    }
    guard shown.count > 1 else { return false }
    selectFlatTab(
      shown[Self.wrapped(index: current, by: forward ? 1 : -1, count: shown.count)])
    return true
  }

  /// The place in the bar ⌘1–9 count to tab `id`, from 1. Nil with grouped tabs, where its strip's
  /// place is what they count.
  func flatTabNumber(ofTab id: TerminalTab.ID) -> Int? {
    guard showsFlatTabs else { return nil }
    return flatTabs().firstIndex { $0.tabID == id }.map { $0 + 1 }
  }

  /// Move flat tab `slot` to `index` in the bar, anywhere in it. Whose tab it is, and what it is split
  /// with, never change.
  func moveFlatTab(_ slot: FlatTabSlot, toIndex index: Int) {
    var order = flatTabs().map(\.slot)
    guard let from = order.firstIndex(of: slot), order.indices.contains(index), index != from
    else { return }
    order.insert(order.remove(at: from), at: index)
    arrangeFlatTabs(order)
  }

  /// Move flat tab `slot` one place along the bar, as VoiceOver's Move Left and Move Right do.
  func stepFlatTab(_ slot: FlatTabSlot, forward: Bool) {
    guard let from = flatTabs().firstIndex(where: { $0.slot == slot }) else { return }
    moveFlatTab(slot, toIndex: from + (forward ? 1 : -1))
  }

  /// Move flat tab `slot` to just before `other`, or last for nil.
  func moveFlatTab(_ slot: FlatTabSlot, before other: FlatTabSlot?) {
    guard let order = flatTabOrder(placing: slot, beside: other, after: false) else { return }
    arrangeFlatTabs(order)
  }

  /// Gives `slot`, new here, its place in the bar: just before `other`, or, `after`, just after it;
  /// last for nil. The user moved no flat tab, so nothing else follows: the sidebar and the strips
  /// keep an order of theirs that the bar doesn't have.
  func placeFlatTab(_ slot: FlatTabSlot, beside other: FlatTabSlot?, after: Bool = false) {
    guard showsFlatTabs || !flatTabOrder.slots.isEmpty,
      let order = flatTabOrder(placing: slot, beside: other, after: after)
    else { return }
    commitFlatTabOrder()
    flatTabOrder.arrange(order)
  }

  private func flatTabOrder(
    placing slot: FlatTabSlot, beside other: FlatTabSlot?, after: Bool
  ) -> [FlatTabSlot]? {
    var order = flatTabs().map(\.slot)
    guard slot != other, let from = order.firstIndex(of: slot) else { return nil }
    order.remove(at: from)
    let at = other.flatMap(order.firstIndex(of:)).map { after ? $0 + 1 : $0 } ?? order.endIndex
    order.insert(slot, at: at)
    return order
  }

  /// Puts the bar's tabs in `order`. The lists that keep each target's tabs together (the sidebar,
  /// the grouped tabs) follow as far as they can: the targets in the order of their first tabs, and
  /// each one's own tabs as they come.
  func arrangeFlatTabs(_ order: [FlatTabSlot]) {
    commitFlatTabOrder()
    flatTabOrder.arrange(order)
    let owners = Dictionary(
      flatTabs().map { ($0.slot, $0.target.id) }, uniquingKeysWith: { first, _ in first })
    var targets: [TargetID] = []
    var tabs: [TargetID: [TerminalTab.ID]] = [:]
    for slot in order {
      guard let owner = owners[slot] else { continue }
      if tabs[owner] == nil { targets.append(owner) }
      if case .tab(let id) = slot {
        tabs[owner, default: []].append(id)
      } else {
        tabs[owner] = []
      }
    }
    arrangeWorkroomTabs(targets)
    for (target, tabs) in tabs { terminals.arrangeTabs(tabs, forTargetID: target) }
  }

  /// Flat tab `item` let go on the panes of workroom `sid`, another than its own: the two show side
  /// by side with the tab in front, still in its own workroom. One step in the history.
  func splitWorkroom(
    droppingFlatTab item: FlatTabItem, beside sid: SidebarID, edge: PaneEdge,
    destinationRect: CGRect
  ) {
    var split = false
    withHistorySuppressed {
      // The tab dropped is the one this visit uses, not the one its workroom had in front.
      arrivingTab = item.tabID
      split = insertWorkroomSplit(
        item.sid, beside: sid, edge: edge, destinationRect: destinationRect)
      arrivingTab = nil
    }
    if split { applyLocation(target: item.sid, tab: item.tabID, recordHistory: true) }
  }

  // MARK: Closing

  /// Where the keyboard goes when tab `id` closes as the selected target's focused tab: nil to
  /// leave it to the target's own rule. Its split keeps it when it has one; otherwise it goes to
  /// the tab last used anywhere in the window, or, when none has been used since launch, the one
  /// that slides into its place. A standalone terminal side by side with something is split with it
  /// too, as splitting one makes the two (ADR 0077), so the other half keeps it.
  func flatCloseSuccessor(of id: TerminalTab.ID, in targetID: TargetID) -> FlatTabItem? {
    guard showsFlatTabs, let selected = selectedTargetID, selected.targetID == targetID,
      !isMovingTerminalsInPlace, !WindowRegistry.shared.isTerminating,
      terminals.splitGroups(targetID).group(containing: id) == nil
    else { return nil }
    if selected.isStandaloneTerminal, terminals.tabCount(forTargetID: targetID) <= 1,
      workroomSplit(containing: selected) != nil
    {
      return nil
    }
    return flatTabToLandOn(leaving: id)
  }

  /// The most recently used flat tab but `leaving`, else its neighbour in the bar.
  func flatTabToLandOn(leaving id: TerminalTab.ID? = nil) -> FlatTabItem? {
    let shown = flatTabs()
    let others = shown.filter { $0.tabID != nil && $0.tabID != id }
    guard !others.isEmpty else { return nil }
    let byID = Dictionary(
      others.compactMap { item in item.tabID.map { ($0, item) } },
      uniquingKeysWith: { first, _ in first })
    if let recent = terminals.recency.panes.ids.lazy.compactMap({ byID[$0] }).first {
      return recent
    }
    guard let id, let at = shown.firstIndex(where: { $0.tabID == id }) else { return others.last }
    return shown[(at + 1)...].first { $0.tabID != nil } ?? shown[..<at].last { $0.tabID != nil }
  }
}

extension AppStore {
  // MARK: The panes' side

  /// Whether a target's tabs show in a strip above its panes.
  var showsTabStrips: Bool { tabGrouping.groupsByWorkroom }

  /// The tabs Focus Terminal Tab 1–9 go to, for Go ▸ Terminal Tab: with flat tabs on, the title
  /// bar's, whichever `target`'s panes ask, nil in the place of a workroom being created.
  func positionedTabIDs(for target: TerminalTarget) -> [TerminalTab.ID?] {
    if showsFlatTabs { return flatTabs().map(\.tabID) }
    return terminals.displayedTabIDs(for: target)
  }

  /// `ids`' names for Go ▸ Terminal Tab, read without observing them, since a title changes at a
  /// spinner's rate. With flat tabs on each says its workroom, as the title bar does.
  func positionedTabTitles(_ ids: [TerminalTab.ID?]) -> [String] {
    let scopes =
      showsFlatTabs ? flatTabContexts(of: displayedWorkroomTargets(observingTitles: false)) : [:]
    return ids.map { id in
      guard let id else { return "New Workroom" }
      let title = terminals.untrackedTitle(ofTab: id) ?? "Terminal"
      let scope = terminals.targetID(ofTab: id)?.sidebarID.flatMap { scopes[$0]?.spoken }
      return scope.map { "\(title) in \($0)" } ?? title
    }
  }
}

/// One tab of a window's flat tabs, or the placeholder of a workroom being created.
struct FlatTabItem: Identifiable, Equatable {
  let slot: FlatTabSlot
  let sid: SidebarID
  let target: TerminalTarget

  var id: FlatTabSlot { slot }

  /// Its tab, nil for a placeholder.
  var tabID: TerminalTab.ID? {
    if case .tab(let id) = slot { id } else { nil }
  }
}
