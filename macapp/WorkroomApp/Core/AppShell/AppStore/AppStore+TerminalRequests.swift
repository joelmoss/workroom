import AppKit
import Foundation
import WorkroomDomain

/// A window as `workroom new` and `workroom close` see it (#693, `TerminalRequests`).
extension AppStore: TerminalRequestHolder {
  func isShowingTarget(_ targetID: TerminalTarget.ID) -> Bool {
    guard let window = hostWindow, window.isVisible, !window.isMiniaturized,
      let selected = selectedTargetID, let shown = targetID.sidebarID
    else { return false }
    return selected == shown
      || workroomSplits.contains { $0.contains(selected) && $0.contains(shown) }
  }

  var isKeyHolder: Bool { hostWindow?.isKeyWindow == true }

  /// In a standalone terminal, the new terminal is a standalone one too, as a split's is (ADR 0077,
  /// `openRequestedStandalone`); anywhere else, it opens in the caller's target.
  ///
  /// A standalone terminal's or a group's request waits its turn behind every regroup queued
  /// before it (`enqueueRegroup`), then looks again for where the caller's tab is now: it may have
  /// joined a group meanwhile, or its group may have dissolved. One whose caller's tab has gone is
  /// `unplaced`, never dropped.
  func showRequestedSession(
    _ session: UUID, label: String?, caller: TerminalTab.ID, in target: TerminalTarget,
    split edge: PaneEdge?, unplaced: @escaping () -> Void
  ) {
    guard target.id.isStandaloneTerminal || target.id.isTerminalGroup else {
      openRequestedPane(
        session, label: label, in: target, beside: edge.map { _ in caller }, on: edge)
      markSessionDirty()
      return
    }
    let section = terminalsSection
    section.enqueueRegroup { [weak self] in
      guard let self, let nowID = self.terminals.targetID(ofTab: caller),
        let now = self.terminalTarget(forID: nowID)
      else { return unplaced() }
      if now.id.isStandaloneTerminal {
        return await self.openRequestedStandalone(
          session, label: label, from: caller, beside: now.id, on: edge, unplaced: unplaced)
      }
      // Tagged with the caller's target as it was asked; with where it opens, if that moved.
      if now.sessionWorkroomKey != target.sessionWorkroomKey {
        _ = await self.terminals.sessionService.retag(
          sessionID: session, workroom: now.sessionWorkroomKey)
      }
      self.openRequestedPane(
        session, label: label, in: now, beside: edge.map { _ in caller }, on: edge)
      self.markSessionDirty()
    }
  }

  /// Shows `session` as a standalone terminal of its own, listed after `caller`, whose tab is
  /// `callerTab`; with `edge`, on that side of it in a split of the window, when there is room. The
  /// selection stays where it is, so the agent that asked keeps the user's keyboard.
  ///
  /// Its session was made with the caller's tag, so it is tagged with its own first, which a quit
  /// brings it back by. One the daemon won't retag is `unplaced`: shown, it would still count as the
  /// caller's, and could be ended as an orphan once the caller closed.
  private func openRequestedStandalone(
    _ session: UUID, label: String?, from callerTab: TerminalTab.ID, beside caller: TargetID,
    on edge: PaneEdge?, unplaced: () -> Void
  ) async {
    let new = UUID()
    guard
      await terminals.sessionService.retag(
        sessionID: session, workroom: TargetID.standalone(new).encoded)
    else { return unplaced() }
    let id = terminalsSection.addStandalone(after: caller, id: new)
    guard let sid = id.sidebarID, let anchor = caller.sidebarID, let target = target(for: sid)
    else {
      terminalsSection.remove(id)
      return unplaced()
    }
    openRequestedPane(session, label: label, in: target, beside: nil, on: nil)
    if let edge,
      insertWorkroomSplit(
        sid, beside: anchor, edge: edge, destinationRect: workroomPaneRect(for: anchor),
        focus: false),
      let tab = terminals.tabs(for: target).first
    {
      placeFlatTab(.tab(tab.id), beside: .tab(callerTab), after: !edge.placesDroppedFirst)
    }
    markSessionDirty()
  }

  func closeRequestedTab(_ tabID: TerminalTab.ID, in target: TerminalTarget) {
    closeFlow.performCloseAskingUnsaved([tabID], for: target)
  }
}
