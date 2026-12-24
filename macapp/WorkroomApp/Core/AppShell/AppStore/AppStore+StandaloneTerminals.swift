import AppKit
import WorkroomDomain

/// Standalone terminals in a window (ADR 0077): opening one, and its row going when its terminal
/// closes. The rows themselves are the app's `TerminalsSection`; the tabs are this window's.
extension AppStore: TerminalsSectionHolder {
  func terminalTitles(forTargetID targetID: TargetID) -> [TerminalTitle] {
    terminals.terminalTitles(forTargetID: targetID)
  }

  func holdsTerminals(forTargetID targetID: TargetID) -> Bool {
    terminals.tabCount(forTargetID: targetID) > 0
  }

  /// Raise this window and show `targetID`'s terminal in it, focused: where a notification, or a
  /// selection made in another window, takes you to a standalone terminal.
  func revealTerminals(forTargetID targetID: TargetID) {
    guard let target = terminalTarget(forID: targetID) else { return }
    // `allTabs`: a popped-out terminal is still this window's, raised in its own window.
    let tab = terminals.focusedTab(for: target)?.id ?? terminals.allTabs(for: target).first?.id
    if let window = window(forTab: tab) { raiseWindow(window) }
    openTerminal(targetID: targetID, tabID: tab)
  }

  /// Raise this window (or the pane's own, when it is popped out) and focus its terminal `tabID`.
  func revealTerminal(_ tabID: TerminalTab.ID, inTarget targetID: TargetID) {
    if let window = window(forTab: tabID) { raiseWindow(window) }
    openTerminal(targetID: targetID, tabID: tabID)
  }

  /// Slides the Quick Terminal's panel in, with a new terminal in it when `newTerminal`: its row's
  /// click and its New Terminal in Group. The panel is the group's only holder, so no window opens
  /// one of its terminals.
  func revealQuickTerminal(newTerminal: Bool = false) {
    guard let panel = terminalsSection.quickTerminalHolder as? QuickTerminalHost else {
      // Not made yet: the summon makes it, with its first terminal.
      QuickTerminalRequest.show.post()
      return
    }
    if newTerminal { panel.newTerminal(in: panel.target) }
    panel.revealTerminals(forTargetID: .quickTerminal)
  }

  /// The window that holds `sid`'s terminal when it is not this one: a standalone terminal is one
  /// terminal, so selecting it here goes there instead.
  func otherHolder(of sid: SidebarID) -> (any TerminalsSectionHolder)? {
    guard case .standalone = sid, let id = sid.targetID, !holdsTerminals(forTargetID: id)
    else { return nil }
    return terminalsSection.holder(of: id, other: self)
  }

  /// What closing this window asks first (ADR 0077): it holds a standalone terminal, which ends
  /// with it. nil when it holds none. A standalone Agents tab runs nothing, so it isn't asked
  /// about (#754).
  var windowClosePrompt: WindowClosePrompt? {
    let held = terminals.activeTargetIDs.filter {
      $0.isStandaloneTerminal && !isAgentsStandalone($0)
    }
    guard !held.isEmpty else { return nil }
    return WindowClosePrompt(
      title: "Close this window?",
      detail: held.count == 1
        ? "It holds a terminal that isn't in a project. Closing the window ends it."
        : "It holds \(held.count) terminals that aren't in a project. Closing the window ends them."
    )
  }

  /// A window closing ends the standalone terminals it holds, and their rows go, and ends its own
  /// terminals in a group: each by its session, so another window's terminals in that group run
  /// on. Not on a quit, which keeps them for the next launch. It stops holding terminals for the
  /// section, so a group it had terminals in is counted without them, and settled: one no other
  /// window holds goes.
  func endStandaloneTerminalsOnClose() async {
    guard !WindowRegistry.shared.isTerminating else { return }
    let groups = terminals.activeTargetIDs.filter(\.isTerminalGroup)
    terminalsSection.unregister(self)
    for id in groups { groupTabsRemoved(id) }
    for id in groups { await terminals.reap(id, endingTargetSessions: false) }
    for id in terminals.activeTargetIDs where id.isStandaloneTerminal {
      await terminals.reap(id)
      terminalsSection.remove(id)
    }
  }

  /// A session `workroom new` made from no pane (#693), taken from the detached list: a
  /// standalone terminal of its own, after the selection, selected, its session tagged with it so
  /// a quit brings it back there.
  func openAsStandaloneTerminal(session: UUID) {
    let id = terminalsSection.addStandalone(after: selectedTargetID?.targetID)
    guard let sid = id.sidebarID, let target = target(for: sid) else { return }
    let service = terminals.sessionService
    Task { _ = await service.retag(sessionID: session, workroom: id.encoded) }
    selectedTargetID = sid
    terminals.addTab(for: target, sessionID: session)
    refreshSelectionHasTabs()
    markSessionDirty()
  }

  /// Resume (#772) of a conversation no workroom holds: a new standalone terminal, placed and
  /// selected as New Standalone Terminal places one, whose tab's new session runs `record` in its
  /// folder. A quit brings it back. False when the row couldn't be made.
  @discardableResult
  func newStandaloneTerminal(
    resuming record: ResumeRecord, failed: @escaping @MainActor () -> Void
  ) -> Bool {
    let id = terminalsSection.addStandalone(after: selectedTargetID?.targetID)
    guard let sid = id.sidebarID, let target = target(for: sid) else { return false }
    selectedTargetID = sid
    terminals.addTab(for: target, resuming: record, failed: failed)
    refreshSelectionHasTabs()
    markSessionDirty()
    return true
  }

  private func makeStandaloneTarget() -> TerminalTarget? {
    let id = terminalsSection.addStandalone(after: selectedTargetID?.targetID)
    guard let sid = id.sidebarID, let target = target(for: sid) else { return nil }
    selectedTargetID = sid
    return target
  }

  /// New Standalone Terminal (⌥⌘T) uses the folder set in “New terminals open in”.
  func newStandaloneTerminal() {
    guard let target = makeStandaloneTarget() else { return }
    terminals.addTab(for: target)
    refreshSelectionHasTabs()
  }

  /// A split in a standalone terminal (⌘D, ⌘⇧D, a pane's or tab's split): a new standalone terminal
  /// in its folder, shown on that side of it in a split of the window. No group is made (ADR 0077).
  /// One the window has no room for opens nothing, and beeps.
  func splitStandalone(_ tabID: TerminalTab.ID, on edge: PaneEdge, in id: TargetID) {
    guard let anchor = id.sidebarID, let split = target(for: anchor) else { return }
    let folder = terminals.tab(tabID, for: split)?.terminal?.cwd
    let new = terminalsSection.addStandalone(after: id)
    let slot = workroomPaneRect(for: anchor)
    guard let sid = new.sidebarID, let target = target(for: sid),
      canInsertWorkroomSplit(sid, beside: anchor, edge: edge, destinationRect: slot)
    else {
      terminalsSection.remove(new)
      NSSound.beep()
      return
    }
    // Its tab first: selected with none, it would empty the inspector and make it load again.
    terminals.addTab(for: target, cwd: folder)
    insertWorkroomSplit(sid, beside: anchor, edge: edge, destinationRect: slot)
    refreshSelectionHasTabs()
    markSessionDirty()
  }

  /// Another app supplied a folder or a program the user just approved. Recheck the owner in
  /// this window: it may have disappeared or changed hosts while the window was opening.
  func openLocalTerminal(in directory: String, executable: String?, owner: TerminalTarget?) -> Bool
  {
    let target: TerminalTarget
    if let owner {
      guard owner.hostID == .local, !owner.isRemoteWorkroom, owner.opensTerminals,
        let current = terminalTarget(forID: owner.id)
      else { return false }
      target = current
    } else {
      guard let standalone = makeStandaloneTarget() else { return false }
      target = standalone
    }
    guard target.hostID == .local, !target.isRemoteWorkroom, target.opensTerminals,
      !lifecycle.isCreationBlocking(target.id), let sid = sidebarID(for: target.id)
    else { return false }
    let tab =
      executable.map { runCommand.startLocalExecutable(at: $0, in: target) }
      ?? terminals.addTab(for: target, cwd: directory)
    applyLocation(target: sid, tab: tab.id, recordHistory: true)
    refreshSelectionHasTabs()
    markSessionDirty()
    OpenByPath.raise(self)
    return true
  }

  /// Where this window's selection goes when the tabs in `closing` were the last of selected
  /// Terminals-section row `targetID`, and so the row goes: a standalone terminal closed, or a
  /// group's last terminal. The previous place this window showed that is still live
  /// (`previousLiveLocation`), else the nearest row above with terminals in this window, else the
  /// nearest below. nil leaves it to the fallback every target has (`selectFallbackWorkroomAfterEmpty`),
  /// and so does a row that stays: moved, or a group another window still has terminals in.
  /// Read before the close prunes the history and drops the row.
  func closeSuccessor(of targetID: TargetID, closing: Set<TerminalTab.ID>)
    -> (sid: SidebarID, tab: TerminalTab.ID?)?
  {
    guard let sid = targetID.sidebarID, sid.isInTerminalsSection, targetID != .quickTerminal,
      selectedTargetID == sid, terminals.tabCount(forTargetID: targetID) == 0,
      terminals.handingOffTo == nil, !WindowRegistry.shared.isTerminating,
      terminalsSection.contains(targetID), terminalsSection.terminalNames(of: targetID).isEmpty
    else { return nil }
    if let previous = previousLiveLocation(excluding: sid, closing: closing) {
      return (previous.target, previous.tab)
    }
    let ids = terminalsSection.entries.map(\.targetID)
    guard let index = ids.firstIndex(of: targetID) else { return nil }
    let nearest = Array(ids[..<index].reversed()) + ids[(index + 1)...]
    return nearest.first { $0 != .quickTerminal && holdsTerminals(forTargetID: $0) }
      .flatMap(\.sidebarID).map { ($0, nil) }
  }

  /// A standalone terminal's row goes once its terminal has left it in every holder: closed, or
  /// moved into another target. Moving to another window keeps it, and so does a quit, which must
  /// bring it back at the next launch. A file or diff opened beside it keeps the row till that goes
  /// too, or there would be no way back to it.
  func standaloneTabsRemoved(_ targetID: TargetID) {
    guard case .standalone = targetID, terminals.handingOffTo != targetID,
      !WindowRegistry.shared.isTerminating, terminalsSection.terminalNames(of: targetID).isEmpty,
      !terminalsSection.allHolders.contains(where: { $0.holdsTerminals(forTargetID: targetID) })
    else { return }
    terminalsSection.remove(targetID)
  }
}

/// What a window asks before it closes (see `AppStore.windowClosePrompt`).
struct WindowClosePrompt: Equatable {
  let title: String
  let detail: String
}
