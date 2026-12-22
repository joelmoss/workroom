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

  /// What each of `items`' targets is called on its tabs: the workroom's name, a root's branch or
  /// a group's name, with the project's before it where two of them would read alike. A standalone
  /// terminal's tab says nothing more than its title.
  func flatTabContexts(_ items: [FlatTabItem]) -> [SidebarID: OpenTabsTabContext] {
    var names: [SidebarID: (project: String?, name: String)] = [:]
    for item in items where names[item.sid] == nil {
      switch item.sid {
      // Its presentation reads its terminal's live title, so it isn't asked for one.
      case .standalone, .project, .creation: continue
      case .terminalGroup: names[item.sid] = (nil, item.target.title)
      case .root(let path):
        names[item.sid] = (
          (path as NSString).lastPathComponent, vcsStatus.rootPresentation(for: path).label
        )
      case .workroom(let path, let name):
        names[item.sid] = (
          (path as NSString).lastPathComponent, displayName(forWorkroom: name, inProject: path)
        )
      }
    }
    let uses = Dictionary(names.values.map { ($0.name, 1) }, uniquingKeysWith: +)
    return names.mapValues { project, name in
      OpenTabsTabContext(project: uses[name, default: 0] > 1 ? project : nil, name: .text(name))
    }
  }

  // MARK: Choosing and moving

  /// Go to a flat tab: its target and it, as one step in the navigation history.
  func selectFlatTab(_ item: FlatTabItem) {
    switch item.slot {
    case .tab(let id): revealTerminal(id, at: item.sid)
    case .creating, .saved: selectWorkroomTab(item.sid)
    }
  }

  /// Move flat tab `slot` to `index` in the bar, as a drag along it does. A tab in a terminal split
  /// takes the split with it. Whose tab it is never changes.
  func moveFlatTab(_ slot: FlatTabSlot, toIndex index: Int) {
    let shown = flatTabs()
    guard let item = shown.first(where: { $0.slot == slot }) else { return }
    commitFlatTabOrder()
    var run: [FlatTabSlot] = []
    if case .tab(let id) = slot {
      run = terminals.split(containing: id, for: item.target)?.tabIDs.map(FlatTabSlot.tab) ?? []
    }
    flatTabOrder?.move(slot, with: run, toIndex: index, of: shown.map(\.slot))
    markSessionDirty()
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
  /// bar's, whichever `target`'s panes ask.
  func positionedTabIDs(for target: TerminalTarget) -> [TerminalTab.ID] {
    showsFlatTabs ? flatTabs().compactMap(\.tabID) : terminals.displayedTabIDs(for: target)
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
