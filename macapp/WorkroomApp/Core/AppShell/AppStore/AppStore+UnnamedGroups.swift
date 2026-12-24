import Foundation
import WorkroomDomain

/// Unnamed terminal groups in a window (#659, ADR 0077): one that is down to one terminal across
/// every holder dissolves back into a standalone terminal; any group goes with its last terminal.
/// Dropping one standalone terminal's row on another's makes a named one in its place. Each is a
/// move of terminals between targets in place (`TerminalsSection.rehome`), which every holder
/// applies to its own terminals here.
extension AppStore {
  /// Drops standalone terminal `dropped`'s row on standalone terminal `destination`'s: once the
  /// user names it (`askGroupName`), a group of the two in `destination`'s place,
  /// `dropped`'s terminal its second tab. Each terminal stays in the window that holds it. Whether
  /// it was named; Cancel drops nothing.
  @discardableResult
  func dropStandalone(_ dropped: SidebarID, onto destination: SidebarID) async -> Bool {
    guard let dropped = dropped.targetID, let destination = destination.targetID,
      let name = await askGroupName(terminalsSection.suggestedGroupName)
    else { return false }
    let section = terminalsSection
    section.enqueueRegroup {
      _ = await section.groupStandalone(dropped, onto: destination, named: name)
    }
    return true
  }

  /// A terminal left group `targetID` in this window, closed or moved: the group is settled
  /// (`settleGroup`), so it goes once no holder has a terminal in it, and an unnamed one that is
  /// down to one becomes a standalone terminal. Not during a quit, which must bring it back as it
  /// was.
  func groupTabsRemoved(_ targetID: TargetID) {
    guard case .terminalGroup = targetID, !WindowRegistry.shared.isTerminating,
      terminalsSection.group(targetID) != nil
    else { return }
    terminalsSection.settleGroup(targetID)
  }

  // MARK: Holder

  func retagTerminals(forTargetID targetID: TargetID, as newID: TargetID) async -> Bool {
    guard let from = terminalTarget(forID: targetID) else {
      return !holdsTerminals(forTargetID: targetID)
    }
    // `allTabs`, popped-out panes included: one can't be handed over in place (`handOffTab`), so
    // nothing moves, and the regroup is refused rather than leave it under a target that goes.
    let tabs = terminals.allTabs(for: from).map(\.id)
    if newID == targetID {
      // An undo: every tab, whatever the daemon answers, which may be why the move stopped.
      for tab in tabs {
        await terminals.restoreSessionTag(ofTab: tab, inTarget: targetID, to: targetID.encoded)
      }
      return true
    }
    guard tabs.allSatisfy({ !terminals.detachedTabIDs.contains($0) }) else { return false }
    var done: [TerminalTab.ID] = []
    for tab in tabs {
      guard await terminals.retagSession(ofTab: tab, inTarget: targetID, as: newID.encoded) else {
        for tab in done {
          await terminals.restoreSessionTag(ofTab: tab, inTarget: targetID, to: targetID.encoded)
        }
        return false
      }
      done.append(tab)
    }
    return true
  }

  func rehomeTerminals(from: TerminalTarget, to newID: TargetID) {
    guard let into = terminalTarget(forID: newID), let old = from.id.sidebarID,
      let new = newID.sidebarID
    else { return }
    let tabs = terminals.tabs(for: from).map(\.id)
    let isNew = terminals.tabCount(forTargetID: newID) == 0
    isMovingTerminalsInPlace = true
    replaceTarget(old, with: new)
    for tab in tabs {
      notifications.repoint(tab: tab, to: newID, in: paneMoveOrigin)
      guard let handOff = terminals.handOffTab(tab, from: from, to: into) else { continue }
      terminals.adopt(handOff) { reopenDetachedPane($0, frame: $1, in: into) }
    }
    isMovingTerminalsInPlace = false
    if isNew { foldNewFlatGroup(newID) }
    // The inspector held still through the move (#806); it follows the moved terminals from here.
    refreshSelectionHasTabs()
    focusHistoryIfShown()
    focusRemoteStateIfShown()
    markSessionDirty()
  }

  /// Puts `new` wherever `old` is in this window: the selection, the title-bar order (pinned first,
  /// so the new tab takes the old one's place, unless it has one of its own, which it keeps), the
  /// side-by-side splits, the expanded terminal rows and the back/forward history.
  private func replaceTarget(_ old: SidebarID, with new: SidebarID) {
    guard let oldID = old.targetID, let newID = new.targetID else { return }
    let order = Self.orderedActiveTargets(
      persisted: workroomTabOrder, active: terminals.activeTargetIDs)
    let joins = order.contains(newID)
    arrangeWorkroomTabs(
      joins ? order.filter { $0 != oldID } : order.map { $0 == oldID ? newID : $0 })
    if workroomSplits.contains(where: { $0.contains(new) }) {
      removeWorkroomSplitMember(old)
      if selectedTargetID == old { withHistorySuppressed { selectedTargetID = new } }
    } else {
      replacePane(old, with: new, takingItsPlace: !joins)
    }
    if expandedTerminalTargets.remove(oldID) != nil { expandedTerminalTargets.insert(newID) }
    foldedFlatGroups.remove(oldID)
    history.retarget(old, to: new)
  }
}
