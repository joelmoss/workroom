import AppKit
import WorkroomDomain

/// Flat tabs in a window (#1005): every tab in one title-bar row. Nothing of their own is kept: they
/// are the window's workroom tabs in their order, each as its tabs in strip order, so the bar, the
/// grouped bar and the sidebar always agree.
extension AppStore {
  /// Whether this window shows flat tabs, rather than a tab per workroom.
  var showsFlatTabs: Bool { !tabGrouping.groupsByWorkroom }

  // MARK: What the bar shows

  /// The window's tabs, left to right, with a placeholder for each workroom being created. Reads
  /// each target's layout and no tab's record, so a title or status change re-runs nothing that
  /// reads only this.
  func flatTabs() -> [FlatTabItem] {
    displayedWorkroomTargets(observingTitles: false).flatMap { sid, target -> [FlatTabItem] in
      let tabs = terminals.displayedTabIDs(forTargetID: target.id)
      // Only a workroom being created is shown with no tab.
      let slots = tabs.isEmpty ? [.creating(target.id)] : tabs.map(FlatTabSlot.tab)
      return slots.map { FlatTabItem(slot: $0, sid: sid, target: target) }
    }
  }

  /// The flat tab on screen with the keyboard: the selected target's focused tab, or its
  /// placeholder while it is being created. Nil for a selected target with no tabs.
  var selectedFlatTab: FlatTabSlot? {
    guard let sid = selectedTargetID, let target = target(for: sid, observingTitle: false)
    else { return nil }
    if let tab = terminals.focusedTabID(forTargetID: target.id) { return .tab(tab) }
    return lifecycle.isCreationBlocking(target.id) ? .creating(target.id) : nil
  }

  /// What each of `items`' targets is called before its tabs, as its grouped tab is: a workroom's
  /// project and name, a root's project or a group's name. A standalone terminal's tab says nothing
  /// more than its title.
  func flatTabContexts(_ items: [FlatTabItem]) -> [SidebarID: OpenTabsTabContext] {
    flatTabContexts(of: items.map { ($0.sid, $0.target) })
  }

  private func flatTabContexts(of targets: [(sid: SidebarID, target: TerminalTarget)])
    -> [SidebarID: OpenTabsTabContext]
  {
    var names: [SidebarID: OpenTabsTabContext] = [:]
    // A standalone terminal's presentation reads its live title, so it isn't asked for one.
    for (sid, target) in targets where names[sid] == nil && target.id.groupsFlatTabs {
      let tab = workroomTabPresentation(sid: sid, target: target)
      names[sid] = OpenTabsTabContext(
        project: tab.workroomName == nil ? nil : tab.primaryLabel,
        name: .text(tab.workroomName ?? tab.primaryLabel))
    }
    return names
  }

  /// Which of `items` are split together or grouped after one name, for how the bar draws them and
  /// what a move may do. A workroom being created has its placeholder alone.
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
      if item.tabID != nil, item.target.id.groupsFlatTabs {
        splits.group[item.slot] = item.target.id
        if foldedFlatGroups.contains(item.target.id) { splits.folded.insert(item.target.id) }
      } else if item.target.id.isStandaloneTerminal {
        splits.standalone[item.slot] = item.target.id
      }
    }
    return splits
  }

  /// Folds target `id`'s tabs behind its name in the bar, or shows them again. Folded while
  /// the window shows it, it stays so until the window next goes to it (`selectedTargetID`), as its
  /// sidebar row does.
  func toggleFlatGroup(_ id: TargetID) {
    if foldedFlatGroups.remove(id) == nil { foldedFlatGroups.insert(id) }
  }

  /// A click on target `id`'s name in the bar: folds its tabs away, or, folded, shows them and goes to
  /// the first.
  func clickFlatGroup(_ id: TargetID) {
    let wasFolded = foldedFlatGroups.contains(id)
    // Going to a tab unfolds only a group that wasn't on screen.
    toggleFlatGroup(id)
    if wasFolded, let first = flatTabs().first(where: { $0.target.id == id }) {
      selectFlatTab(first)
    }
  }

  /// Folds target `id`'s flat tabs, if it has any here to fold, or has some coming: a remote
  /// workroom's wait for its host.
  func foldFlatGroup(_ id: TargetID) {
    guard id.groupsFlatTabs,
      terminals.tabCount(forTargetID: id) > 0 || deferredTargetSessions[id] != nil
        || hostLayouts.fetching.contains(id)
    else { return }
    foldedFlatGroups.insert(id)
  }

  /// Folds group `id`, just made of terminals that aren't on screen, as Collapse workrooms and
  /// groups you're not in folds any other: its panes never leave the screen to fold it.
  func foldNewFlatGroup(_ id: TargetID) {
    guard tabGrouping.collapsesIdleGroups, !targetsOnScreen.contains(id) else { return }
    foldFlatGroup(id)
  }

  /// Folds every group with no panes on screen, for Collapse workrooms and groups you're not in as
  /// it is turned on. From then on each folds as its panes leave (`followFlatGroupsOnScreen`), so one
  /// opened by hand to look inside stays open until then.
  func foldIdleFlatGroups() {
    let shown = targetsOnScreen
    for id in terminals.activeTargetIDs where !shown.contains(id) { foldFlatGroup(id) }
  }

  /// The targets whose panes the window shows: the one selected, and any side by side with it.
  private var targetsOnScreen: Set<TargetID> {
    guard let selected = selectedTargetID else { return [] }
    return Set((visibleWorkroomSplit?.tabIDs ?? [selected]).compactMap(\.targetID))
  }

  /// With Collapse workrooms and groups you're not in on, folds the groups whose panes have left the
  /// screen and unfolds those whose panes came onto it. Run after each change to the selection or to
  /// the workroom splits, so one ending folds the workroom it takes away.
  func followFlatGroupsOnScreen() {
    let shown = targetsOnScreen
    let before = lastTargetsOnScreen
    guard shown != before else { return }
    lastTargetsOnScreen = shown
    guard tabGrouping.collapsesIdleGroups else { return }
    for id in before.subtracting(shown) { foldFlatGroup(id) }
    foldedFlatGroups.subtract(shown.subtracting(before))
  }

  /// Goes to the terminal of target `id` that has waited longest in this window. Those are the ones
  /// its name in the bar counts; the target's terminals in another window are not (`showWaiting(
  /// inSectionTarget:)` takes in every window's).
  func showWaiting(inFlatGroup id: TargetID) {
    guard let tab = terminals.blockedTabs(forTargetID: id).first?.tab else { return }
    revealTerminal(tab, inTarget: id)
  }

  /// What `target` is called where an action on its tabs has to say whose they are: the name before
  /// its flat tabs. Nil with grouped tabs, whose strips hold one target's, and for a standalone
  /// terminal, which has no name before it. Every tab's menu asks, each time the tab is drawn, so it
  /// reads no other target.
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

  /// Whose flat tab, or name, is under `screenPoint`; nil for one scrolled out of sight there.
  func flatTabTarget(at screenPoint: CGPoint) -> SidebarID? {
    guard showsFlatTabs, let run = flatTabRun, let window = run.window else { return nil }
    let row = window.convertToScreen(run.convert(run.bounds, to: nil))
    let point = CGPoint(x: screenPoint.x - row.minX, y: row.maxY - screenPoint.y)
    let shown = flatTabsShown
    guard (shown.minX...shown.maxX).contains(point.x),
      let cell = flatTabFrames.first(where: { $0.value.contains(point) })?.key
    else { return nil }
    switch cell {
    case .group(let id): return sidebarID(for: id)
    case .tab(let slot): return flatTabs().first { $0.slot == slot }?.sid
    }
  }

  /// Where a terminal dragged from anywhere but the flat tabs themselves can be let go among them, in
  /// `window`: before or after a group's tab, on a group's name or a standalone terminal's tab, or in
  /// the space round them. Only on what shows of the row: tabs scrolled out of sight take nothing.
  func flatTabDropZones(in window: NSWindow) -> [TerminalDragSession.Zone] {
    guard showsFlatTabs, let run = flatTabRun, run.window === window else { return [] }
    let row = window.convertToScreen(run.convert(run.bounds, to: nil))
    let shown = flatTabsShown
    // What shows of `rect`, on screen. Nil for nothing.
    func visible(_ rect: CGRect) -> CGRect? {
      let from = max(rect.minX, shown.minX)
      let to = min(rect.maxX, shown.maxX)
      guard from < to else { return nil }
      return CGRect(
        x: row.minX + from, y: row.maxY - rect.maxY, width: to - from, height: rect.height)
    }
    var zones: [TerminalDragSession.Zone] = []
    var targets: [(sid: SidebarID, rect: CGRect)] = []
    for item in flatTabs() {
      let groups = item.target.id.groupsFlatTabs
      let isFirst = targets.last?.sid != item.sid
      let cells: [FlatTabCell] =
        groups && isFirst ? [.group(item.target.id), .tab(item.slot)] : [.tab(item.slot)]
      for cell in cells {
        guard let frame = flatTabFrames[cell] else { continue }
        if let last = targets.last, last.sid == item.sid {
          targets[targets.count - 1].rect = last.rect.union(frame)
        } else {
          targets.append((item.sid, frame))
        }
        guard let rect = visible(frame) else { continue }
        if groups, case .tab(.tab(let tab)) = cell {
          zones.append(
            .init(
              zone: .tab(tab, in: item.sid, after: false), rect: rect, isPaneTab: true,
              isFlatTab: true))
        } else {
          zones.append(
            .init(zone: .target(item.sid), rect: rect, isTitleBarTab: true, isFlatTab: true))
        }
      }
    }
    // Those out of sight past the end count as at the window's edge, so that one let go over the
    // buttons goes before them, where the row was cut off.
    let edge = window.frame.maxX
    let places = targets.compactMap { target -> (sid: SidebarID, rect: CGRect)? in
      if let rect = visible(target.rect) { return (target.sid, rect) }
      guard target.rect.minX >= shown.maxX else { return nil }
      return (target.sid, CGRect(x: edge, y: row.minY, width: 0, height: row.height))
    }
    let start = row.minX + shown.minX
    zones.append(
      .init(
        zone: .titleBarGap(before: nil),
        rect: CGRect(x: start, y: row.minY, width: max(edge - start, 0), height: row.height),
        isFlatTab: true, titleBarTabs: places))
    return zones
  }

  // MARK: Choosing and moving

  /// Go to a flat tab: its target and it, as one step in the navigation history.
  func selectFlatTab(_ item: FlatTabItem) {
    switch item.slot {
    case .tab(let id): revealTerminal(id, at: item.sid)
    case .creating: selectWorkroomTab(item.sid)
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

  /// Move flat tab `slot` to `index` in the bar, as near as its splits and group allow
  /// (`FlatTabReorder`). Whose tab it is never changes.
  func moveFlatTab(_ slot: FlatTabSlot, toIndex index: Int) {
    let shown = flatTabs()
    guard shown.indices.contains(index), let reorder = reorder(.tab(slot), in: shown) else {
      return
    }
    arrangeFlatTabs(reorder.order(toIndex: index, of: slot))
  }

  /// Move a flat tab, or a target's group of them by its name, one place along the bar, as
  /// VoiceOver's Move Left and Move Right do.
  func stepFlatTab(_ cell: FlatTabCell, forward: Bool) {
    guard let order = reorder(cell, in: flatTabs())?.order(steppingForward: forward) else { return }
    arrangeFlatTabs(order)
  }

  private func reorder(_ cell: FlatTabCell, in shown: [FlatTabItem]) -> FlatTabReorder? {
    FlatTabReorder(cell, in: shown.map(\.slot), splits: flatTabSplits(shown))
  }

  /// Puts the bar's tabs in `order`, which a `FlatTabReorder` made, each target's together: the
  /// workroom tabs in the order of their first ones, and each one's own tabs as they come.
  func arrangeFlatTabs(_ order: [FlatTabSlot]) {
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

  /// Whether `cell`, flat tab `item` or the group it leads, can go to `landing`, by the rules of
  /// every terminal drag (`terminalDrop`): a file's tab or a run command's stays in its workroom, and
  /// a workroom joins nothing.
  func canLandFlatTab(
    _ cell: FlatTabCell, of item: FlatTabItem, _ landing: FlatTabReorder.Landing
  ) -> Bool {
    guard let source = dragSource(cell, of: item), let zone = dropZone(of: landing) else {
      return false
    }
    return terminalDrop(source, on: zone) != nil
  }

  /// Moves the terminals of `cell`, flat tab `item` or the group it leads, to `landing`: into a
  /// group, out on their own, or, on a standalone terminal's tab, into a group the user names.
  /// Whether they went.
  @discardableResult
  func landFlatTab(
    _ cell: FlatTabCell, of item: FlatTabItem, _ landing: FlatTabReorder.Landing
  ) async -> Bool {
    guard canLandFlatTab(cell, of: item, landing), let source = dragSource(cell, of: item),
      let zone = dropZone(of: landing)
    else { return false }
    guard case .between(_, let after, let before) = landing, let tab = item.tabID else {
      return await dropTerminals(source, on: zone)
    }
    return await movePaneToStandalone(
      tab, of: item.target, source: terminals, notifications: notifications,
      titleBarBefore: .some(before.flatMap(flatTabOwner)),
      titleBarAfter: .some(after.flatMap(flatTabOwner)))
  }

  private func dragSource(_ cell: FlatTabCell, of item: FlatTabItem) -> TerminalDragSource? {
    if case .group = cell { return .entry(item.sid) }
    return item.tabID.map { .terminal($0, of: item.sid) }
  }

  private func dropZone(of landing: FlatTabReorder.Landing) -> PaneDropZone? {
    switch landing {
    case .between: return .standalone
    case .onto(.tab(let slot)): return flatTabOwner(slot).map(PaneDropZone.target)
    case .onto(.group(let id)): return id.sidebarID.map(PaneDropZone.target)
    case .join(let id, let before):
      guard let sid = id.sidebarID else { return nil }
      if case .tab(let tab) = before { return .tab(tab, in: sid, after: false) }
      return .target(sid)
    }
  }

  private func flatTabOwner(_ slot: FlatTabSlot) -> SidebarID? {
    flatTabs().first { $0.slot == slot }?.sid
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
