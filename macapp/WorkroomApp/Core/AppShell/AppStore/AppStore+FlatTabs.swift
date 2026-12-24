import Foundation
import WorkroomDomain

/// Flat tabs in a window (#1005): every tab in one title-bar row, in an order of the window's own.
/// The tabs, splits and focus stay each target's (`TerminalPanes`); `flatTabOrder` holds only the
/// order, kept up to date before every change to what it is read with (`commitFlatTabOrder`).
extension AppStore {
  /// Whether this window shows flat tabs, rather than a tab per workroom.
  var showsFlatTabs: Bool { !tabGrouping.groupsByWorkroom }

  // MARK: What the bar shows

  /// The window's tabs in flat order, with a placeholder for each workroom being created. Reads
  /// each target's layout and no tab's record, so a title or status change re-runs nothing that
  /// reads only this.
  func flatTabs() -> [FlatTabItem] {
    let targets = flatTargets()
    var ownerOf: [FlatTabSlot: (sid: SidebarID, target: TerminalTarget)] = [:]
    for entry in targets {
      guard let sid = entry.sid, let target = entry.target else { continue }
      for tab in entry.held.tabs { ownerOf[.tab(tab)] = (sid, target) }
      if entry.held.isCreating { ownerOf[.creating(entry.held.id)] = (sid, target) }
    }
    return (flatTabOrder ?? FlatTabOrder()).reconciled(with: targets.map(\.held)).slots
      .compactMap { slot in
        ownerOf[slot].map { FlatTabItem(slot: slot, sid: $0.sid, target: $0.target) }
      }
  }

  /// The flat tab on screen with the keyboard: the selected target's focused tab, or its
  /// placeholder while it is being created. Nil for a selected target with no tabs.
  var selectedFlatTab: FlatTabSlot? {
    guard let target = selectedTarget else { return nil }
    if let tab = terminals.focusedTabID(forTargetID: target.id) { return .tab(tab) }
    return lifecycle.isCreationBlocking(target.id) ? .creating(target.id) : nil
  }

  /// What each of `items`' targets is called before its tabs: the workroom's name, a root's project
  /// or a group's name. Where two of them would read alike, a workroom's project goes before it, and
  /// before a project the folder it is in. A standalone terminal's tab says nothing more than its
  /// title.
  func flatTabContexts(_ items: [FlatTabItem]) -> [SidebarID: OpenTabsTabContext] {
    flatTabContexts(of: items.map { ($0.sid, $0.target) })
  }

  private func flatTabContexts(of targets: [(sid: SidebarID, target: TerminalTarget)])
    -> [SidebarID: OpenTabsTabContext]
  {
    var names: [SidebarID: (project: String?, name: String)] = [:]
    for (sid, target) in targets where names[sid] == nil {
      switch sid {
      // Its presentation reads its terminal's live title, so it isn't asked for one.
      case .standalone, .project, .creation: continue
      case .terminalGroup: names[sid] = (nil, target.title)
      case .root(let path):
        let folder = (path as NSString).deletingLastPathComponent
        names[sid] = ((folder as NSString).lastPathComponent, (path as NSString).lastPathComponent)
      case .workroom(let path, let name):
        names[sid] = (
          (path as NSString).lastPathComponent, displayName(forWorkroom: name, inProject: path)
        )
      }
    }
    let uses = Dictionary(names.values.map { ($0.name, 1) }, uniquingKeysWith: +)
    return names.mapValues { project, name in
      OpenTabsTabContext(project: uses[name, default: 0] > 1 ? project : nil, name: .text(name))
    }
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

  /// Folds target `id`'s flat tabs, if it has any here to fold.
  func foldFlatGroup(_ id: TargetID) {
    guard id.groupsFlatTabs, terminals.tabCount(forTargetID: id) > 0 else { return }
    foldedFlatGroups.insert(id)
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
  /// terminal, which is one tab.
  func tabScopeName(for target: TerminalTarget) -> String? {
    guard showsFlatTabs, let sid = target.id.sidebarID else { return nil }
    return flatTabContexts(of: displayedWorkroomTargets())[sid]?.spoken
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

  /// The targets the workroom shortcuts go through (⌥⌘1–9, ⇧⌥⌘→ and ⇧⌥⌘←): with flat tabs on, by
  /// where the first tab of each is.
  func navigableWorkroomTargets() -> [(sid: SidebarID, target: TerminalTarget)] {
    guard showsFlatTabs else { return displayedWorkroomTargets() }
    var seen: Set<SidebarID> = []
    return flatTabs().compactMap { seen.insert($0.sid).inserted ? ($0.sid, $0.target) : nil }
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

  /// Puts the bar's tabs in `order`, which a `FlatTabReorder` made.
  func arrangeFlatTabs(_ order: [FlatTabSlot]) {
    commitFlatTabOrder()
    flatTabOrder?.arrange(order)
    markSessionDirty()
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

  // MARK: Keeping the order

  /// The targets this window holds anything of, in grouped order: those with tabs or being
  /// created, and those whose saved tabs are still to be restored.
  private func flatTargets() -> [FlatTarget] {
    let splitOf = workroomSplitGroupIndices()
    let creating = Dictionary(
      lifecycle.creationRuns.values.compactMap { run in
        lifecycle.paneID(of: run).targetID.map { ($0, lifecycle.paneID(of: run)) }
      }, uniquingKeysWith: { first, _ in first })
    var held: [FlatTarget] = []
    let active = terminals.activeTargetIDs.union(deferredTargetSessions.keys).union(creating.keys)
    for id in Self.orderedActiveTargets(persisted: workroomTabOrder, active: active) {
      let sid = sidebarID(for: id) ?? creating[id]
      let tabs = terminals.displayedTabIDs(forTargetID: id)
      held.append(
        FlatTarget(
          held: FlatTabOrder.Target(
            id: id, tabs: tabs, splits: terminals.splitGroups(id),
            workroomSplit: sid.flatMap { splitOf[$0] }, isCreating: creating[id] != nil,
            savedKeys: tabs.isEmpty ? deferredTargetSessions[id]?.tabs.map(\.key) ?? [] : []),
          sid: sid, target: sid.flatMap { target(for: $0) }))
    }
    return held
  }

  private struct FlatTarget {
    let held: FlatTabOrder.Target
    let sid: SidebarID?
    let target: TerminalTarget?
  }

  /// Writes down the order as the window shows it now. Run before each change to a target's layout,
  /// a workroom split or the grouped order, so the change is the only thing the next read has to
  /// place: a tab keeps its place when the one beside it closes or its split ends.
  ///
  /// Nothing until flat tabs are first on in this window, so they start from the grouped order as
  /// it is then.
  func commitFlatTabOrder() {
    guard !holdsFlatTabOrder, flatTabOrder != nil || showsFlatTabs else { return }
    let order = (flatTabOrder ?? FlatTabOrder()).reconciled(with: flatTargets().map(\.held))
    if order != flatTabOrder { flatTabOrder = order }
  }

  /// A tab opened beside `anchor` (a split, `workroom open`), or dropped there: it sits beside it
  /// in the bar too. The order was written down just before this change, so it holds the anchor
  /// where it was.
  func flatTabPlaced(_ tab: TerminalTab.ID, after anchor: TerminalTab.ID) {
    flatTabOrder?.place(tab, after: anchor)
  }

  /// Terminals of this window are about to join `target`, which has some already. Its tabs stand
  /// together, so they go after its last: kept in place, one from before them in the bar would bring
  /// all of them over.
  func flatTabsJoining(_ target: TargetID, _ tabs: [TerminalTab.ID]) {
    guard target.groupsFlatTabs, !isMovingTerminalsInPlace else { return }
    flatTabOrder?.forget(tabs)
  }

  /// Forgets the places of closed tabs, once whatever closed them is done: a run tab's restart
  /// closes it and gives its place to the new one.
  func pruneFlatTabOrderSoon() {
    guard flatTabOrder != nil else { return }
    Task { [weak self] in
      guard let self, let order = self.flatTabOrder else { return }
      let pruned = order.pruned(isOpen: self.terminals.containsTab)
      if pruned != order { self.flatTabOrder = pruned }
    }
  }

  // MARK: Closing

  /// Where the keyboard goes when tab `id` closes as the selected target's focused tab: nil to
  /// leave it to the target's own rule. Its split keeps it when it has one; otherwise it goes to
  /// the tab last used anywhere in the window, or, when none has been used since launch, the one
  /// that slides into its place.
  func flatCloseSuccessor(of id: TerminalTab.ID, in targetID: TargetID) -> FlatTabItem? {
    guard showsFlatTabs, selectedTargetID?.targetID == targetID, !isMovingTerminalsInPlace,
      !WindowRegistry.shared.isTerminating,
      terminals.splitGroups(targetID).group(containing: id) == nil
    else { return nil }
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

  // MARK: Saving and restoring

  /// The flat order as `session.json` keeps it, over the tabs in `targets`, which is what is being
  /// saved. Nil in a window that has never shown flat tabs.
  func captureFlatTabs(of targets: [TargetSession]) -> [FlatTabReference]? {
    guard flatTabOrder != nil || showsFlatTabs else { return nil }
    var targetOf: [String: String] = [:]
    for target in targets {
      for tab in target.tabs { targetOf["\(target.targetID)\n\(tab.key)"] = target.targetID }
    }
    let held = flatTargets().map(\.held)
    let ownerOf = Dictionary(
      held.flatMap { target in target.tabs.map { ($0, target.id) } },
      uniquingKeysWith: { first, _ in first })
    return (flatTabOrder ?? FlatTabOrder()).reconciled(with: held).slots.compactMap { slot in
      let reference: FlatTabReference
      switch slot {
      case .tab(let id):
        guard let owner = ownerOf[id] else { return nil }
        reference = FlatTabReference(target: owner.encoded, key: id.uuidString)
      case .saved(let target, let key):
        reference = FlatTabReference(target: target.encoded, key: key)
      case .creating: return nil
      }
      return targetOf["\(reference.target)\n\(reference.key)"] == nil ? nil : reference
    }
  }

  /// Takes up a saved window's flat order before its tabs are restored: each place is its target's
  /// saved tab's until `restoreTabs` brings it back.
  func adoptFlatTabs(_ saved: [FlatTabReference]?) {
    flatTabOrder = saved.map { references in
      FlatTabOrder(
        slots: references.compactMap { reference in
          TargetID(encoded: reference.target).map { .saved($0, key: reference.key) }
        })
    }
  }

  /// Restores `saved`'s tabs into `target`, each into its own place in the flat order. `held` is
  /// this Mac's copy when `saved` is its host's: the order names this Mac's keys, so the host's
  /// tabs are matched to them.
  @discardableResult
  func restoreTabs(_ saved: TargetSession, for target: TerminalTarget, held: TargetSession? = nil)
    -> TerminalPanes.RestoreResult
  {
    let wasHolding = holdsFlatTabOrder
    holdsFlatTabOrder = true
    defer { holdsFlatTabOrder = wasHolding }
    let result = terminals.restore(saved, for: target) {
      reopenDetachedPane($0, frame: $1, in: target)
    }
    guard flatTabOrder != nil else { return result }
    let keys = FlatTabOrder.keys(of: held ?? saved, in: saved)
    flatTabOrder?.resolveSaved(
      target.id, restored: keys.compactMapValues { result.tabIDs[$0] })
    return result
  }
}

extension AppStore {
  // MARK: The panes' side

  /// Whether a target's tabs show in a strip above its panes.
  var showsTabStrips: Bool { tabGrouping.groupsByWorkroom }

  /// The tabs Focus Terminal Tab 1–9 go to, for Go ▸ Terminal Tab: with flat tabs on, the title
  /// bar's, whichever `target`'s panes ask, nil in the place of a workroom being created.
  func positionedTabIDs(for target: TerminalTarget) -> [TerminalTab.ID?] {
    showsFlatTabs
      ? flatTabs().map(\.tabID) : terminals.displayedTabIDs(for: target).map(Optional.some)
  }

  /// `ids`' names for Go ▸ Terminal Tab, read without observing them, since a title changes at a
  /// spinner's rate. With flat tabs on each says its workroom, as the title bar does.
  func positionedTabTitles(_ ids: [TerminalTab.ID?]) -> [String] {
    let scopes = showsFlatTabs ? flatTabContexts(of: displayedWorkroomTargets()) : [:]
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
