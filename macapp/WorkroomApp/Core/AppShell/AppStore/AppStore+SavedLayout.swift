import AppKit
import Foundation
import OSLog
import WorkroomDomain

/// What one window contributes to the saved session (issue #46). `SavedLayoutCoordinator` decides when
/// this runs; `SavedLayoutStore` owns the file.
///
/// Capture reads only through existing public queries plus the one new
/// `TerminalPanes.sessionCapture(forTargetID:)`, so each target's pane state stays private where
/// it belongs.
extension AppStore {
  /// This window's whole restorable state, right now.
  ///
  /// Runs on the main actor and must stay cheap: it is called on every coalesced save, and (via the
  /// ceiling) at a steady cadence while terminals are busy. It walks a few dozen small values and
  /// allocates no views — the expensive part, encoding, happens off the main actor in `SavedLayoutStore`.
  func captureWindowSession() -> WindowSession {
    let targets = captureTargetSessions()
    return WindowSession(
      windowKey: sessionKey.uuidString,
      frame: hostWindow.map { NSStringFromRect($0.frame) },
      isKey: hostWindow?.isKeyWindow ?? false,
      selectedTargetID: selectedTargetID?.targetID?.encoded,
      targets: targets,
      workroomSplits: captureWorkroomSplits(),
      expandedTargets: expandedTerminalTargets.isEmpty
        ? nil : expandedTerminalTargets.sorted().map(\.encoded),
      unfoldedOpenTargets: unfoldedOpenTargets.isEmpty
        ? nil : unfoldedOpenTargets.sorted().map(\.encoded),
      foldedSelectedTarget: foldedSelectedOpenTarget?.encoded,
      foldedOpenProjects: foldedOpenProjects.isEmpty ? nil : foldedOpenProjects.sorted(),
      sidebarView: sidebarView == .open ? nil : sidebarView.rawValue,
      workroomTabOrder: captureWorkroomTabOrder(of: targets), flatTabs: captureFlatTabs(of: targets)
    )
  }

  /// The order of the title bar's flat tabs, of those in `targets`, which is what is being saved. Nil
  /// for a window that has shown none.
  private func captureFlatTabs(of targets: [TargetSession]) -> [FlatTabReference]? {
    let owners = Dictionary(
      targets.flatMap { target in target.tabs.map { ($0.key, target.targetID) } },
      uniquingKeysWith: { first, _ in first })
    let places = currentFlatTabOrder.slots.compactMap { slot -> FlatTabReference? in
      let key: String
      switch slot {
      case .tab(let id): key = id.uuidString
      case .saved(_, let saved): key = saved
      case .creating: return nil
      }
      return owners[key].map { FlatTabReference(target: $0, key: key) }
    }
    return places.isEmpty ? nil : places
  }

  /// The order of the workroom tabs of `targets`, which is what is being saved. Nil with none.
  private func captureWorkroomTabOrder(of targets: [TargetSession]) -> [String]? {
    let saved = Set(targets.map(\.targetID))
    let order = currentWorkroomTabOrder.map(\.encoded).filter(saved.contains)
    return order.isEmpty ? nil : order
  }

  /// Restores `saved`'s tabs into `target`. The selected one's shown tab counts as the last used,
  /// though the selection came back before it.
  /// `held`: this Mac's own copy, when `saved` is the host's, whose keys another Mac may have given.
  @discardableResult
  func restoreTabs(
    _ saved: TargetSession, for target: TerminalTarget, replacing held: TargetSession? = nil
  ) -> TerminalPanes.RestoreResult {
    let result = terminals.restore(saved, for: target) {
      reopenDetachedPane($0, frame: $1, in: target)
    }
    var restored = result.tabIDs
    for (key, theirs) in held.map({ HostLayout.keys(of: $0, in: saved) }) ?? [:] {
      restored[key] = result.tabIDs[theirs]
    }
    flatTabOrder.resolveSaved(target.id, restored: restored)
    if selectedTargetID?.targetID == target.id { recordShownTab() }
    return result
  }

  private static let sessionLogger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "session")

  /// Every target that currently owns panes, in a stable order so an unchanged layout produces an
  /// unchanged document — which is what lets the coordinator's equality gate drop the write.
  ///
  /// **The caps are enforced here, not only on read.** `SessionFile.sanitized()` drops anything over
  /// them at restore, so a capture that ignored them would let the app author a file it then
  /// truncates on every single launch — the user losing the same targets forever, silently. Applying
  /// the same limit at both ends means what is written is exactly what comes back, and the drop is
  /// logged the one time it happens rather than being invisible.
  private func captureTargetSessions() -> [TargetSession] {
    // Held-back targets are written back as they were read, so a launch that can't reach a remote
    // workroom doesn't lose its panes; one whose workroom is gone is dropped.
    let held = deferredTargetSessions.filter { id, _ in
      terminals.tabCount(forTargetID: id) == 0 && terminalTarget(forID: id) != nil
    }
    let active = terminals.activeTargetIDs.union(held.keys).sorted()
    if active.count > SessionLimits.maxTargetsPerWindow {
      let message =
        "session capture is over the target cap — persisting "
        + "\(SessionLimits.maxTargetsPerWindow) of \(active.count)"
      Self.sessionLogger.notice("\(message, privacy: .public)")
    }
    let stoppedAtQuit = runCommands.quitStopsRuns ? runCommand.liveRunTabs : []
    return active.prefix(SessionLimits.maxTargetsPerWindow).compactMap { targetID in
      if let saved = held[targetID] { return saved }
      guard let captured = terminals.sessionCapture(forTargetID: targetID) else { return nil }

      // Tabs the bridge refuses (Investigate tabs), and runs a quit is stopping, drop out here,
      // and the split leaf that pointed at one collapses with them — `LayoutNode.capture` applies the same rule `PaneLayout.removingLeaf`
      // does, so a split can never be left addressing a pane that was not written.
      var keysByTabID: [TerminalTab.ID: String] = [:]
      var tabs: [TabSession] = []
      for tab in captured.tabs {
        guard tabs.count < SessionLimits.maxTabsPerTarget else { break }
        let key = tab.id.uuidString
        guard !stoppedAtQuit.contains(tab.id), var session = TabSession(key: key, tab: tab)
        else { continue }
        session.terminal?.viewport = terminals.surface(tab)?.lastViewport
        // A detached pane records its window's LIVE frame (issue #172) — asked of the controller
        // rather than cached, so a window the user moved is persisted where it actually is.
        if let frame = detachedPanes.frame(for: tab.id) {
          session.detachedFrame = NSStringFromRect(frame)
        }
        keysByTabID[tab.id] = key
        tabs.append(session)
      }
      guard !tabs.isEmpty else { return nil }

      let splits = captured.splits.compactMap { layout in
        LayoutNode<String>.capture(layout) { keysByTabID[$0] }
      }
      return withHostLayoutState(
        TargetSession(
          targetID: targetID.encoded, tabs: tabs, splits: splits,
          focusedKey: captured.focused.flatMap { keysByTabID[$0] },
          terminalCounter: captured.counter), of: targetID)
    }
  }

  /// The workroom-into-workroom split groups, with `SidebarID` leaves reduced to the same target-id
  /// strings `Defaults[.sidebarSelection]` and `workroomTabOrder` already persist (`TargetID.encoded`)
  /// — so no new id format ships, and restore reads them back through `TargetID(encoded:)` and
  /// `validatedSelection` (dropping any that no longer exist).
  private func captureWorkroomSplits() -> [LayoutNode<String>] {
    workroomSplits.compactMap { layout in
      LayoutNode<String>.capture(layout) { $0.targetID?.encoded }
    }
  }

  /// Tell the coordinator this window changed. Every dirty source funnels through here so there is
  /// one place to look when asking "what causes a save?".
  func markSessionDirty() {
    SavedLayoutCoordinator.shared.markDirty()
  }

  // MARK: Restore

  /// Adopt this window's saved session, once. Called from `attachWindow` — see the comment there for
  /// why not from the view initialiser.
  func claimSessionIfNeeded() {
    guard !didClaimSession else { return }
    didClaimSession = true
    // Every ⌘N window opens blank, matching how the persisted selection already behaves.
    guard claimsSavedSession else { return }
    guard
      let claimed = projectStore.claimSession(for: sessionKey, isLaunchWindow: isRestoreWindow)
    else { return }
    pendingSessionRestore = claimed
    // Keep the window's identity stable across launches: it now owns this session's slot.
    if let key = UUID(uuidString: claimed.windowKey) { sessionKey = key }
    // The session owns selection; `Defaults[.sidebarSelection]` (already loaded into
    // `pendingRestoreSelection`) stays as the cold-start fallback for a launch with no session file.
    // Feeding the session's value through the SAME field means `apply` needs no second branch.
    //
    // Assigned UNCONDITIONALLY, nil included: a saved window that had nothing selected must come back
    // with nothing selected. Overwriting only on non-nil would let the single-slot Defaults key —
    // last written by whichever OTHER window was active — decide this window's selection, which is
    // exactly the per-window authority the session file exists to provide.
    pendingRestoreSelection = claimed.selectedTargetID.flatMap(TargetID.init(encoded:))
    // The sidebar's view (ADR 0083) depends on nothing loading, so it comes back with the claim,
    // before the window's first restore: no flash of the Open Tabs view in a window saved on Projects.
    // A value this build doesn't know shows Open, as does the Agents view with its lab off.
    sidebarView =
      claimed.sidebarView.flatMap(SidebarView.init(rawValue:))
      .flatMap { $0.isAvailable(agentsLab: agentsLab.isOn) ? $0 : nil } ?? .open
    // A window an older build saved on its Agents page (`agentsTab`) comes back with an Agents
    // tab, once the terminals have; with its lab off, without one.
    pendingRestoreAgentsTab = claimed.agentsTab == true && agentsLab.isOn
  }

  /// Rehydrate the claimed session at the end of `apply(_:)`. One-shot: `apply` runs twice per
  /// bootstrap (`load("none")` then `load("fast")`), and reloads come through it too.
  func restorePersistedSessionIfPending(in projects: [Project]) {
    guard let session = pendingSessionRestore else { return }
    let interval = LaunchSignposts.begin("Restore saved terminals")
    defer { LaunchSignposts.end("Restore saved terminals", interval) }
    pendingSessionRestore = nil
    defer { projectStore.finishSessionRestore() }

    // Before any tab is back, so that each target takes its place. A window saved without one, by an
    // older build, keeps the app's last order.
    if let order = session.workroomTabOrder {
      arrangeWorkroomTabs(order.compactMap(TargetID.init(encoded:)))
    }
    flatTabOrder = FlatTabOrder(slots: savedFlatTabs(in: session))
    var restoredTargetIDs: Set<TerminalTarget.ID> = []
    for saved in session.targets {
      // A target that no longer resolves — its workroom was deleted between launches — is dropped
      // whole, the same self-heal `validatedSelection` and `pruneWorkroomSplitToLiveLeaves` apply.
      guard
        let sid = liveSelection(
          TargetID(encoded: saved.targetID)?.sidebarID, in: projectStore.projects),
        let target = target(for: sid)
      else { continue }
      // A remote workroom this app can't reach (#253) waits: its terminals built now would be
      // shells on this Mac, which would read as the workroom's once it is reachable.
      if target.remoteHost == nil, target.isRemoteWorkroom {
        deferredTargetSessions[target.id] = saved
        continue
      }
      // A remote workroom whose host keeps its layout waits for the host's copy, which may be
      // newer than this one (#255, D4).
      if target.remoteWorkroomID != nil, target.remoteHost != nil {
        deferredTargetSessions[target.id] = saved
        fetchHostLayoutIfNeeded(for: target)
        continue
      }
      let result = restoreTabs(saved, for: target)
      guard result.count > 0 else { continue }
      restoredTargetIDs.insert(target.id)
    }

    // The workroom-into-workroom split groups (issue #23). A leaf whose workroom is gone collapses,
    // and a group left with fewer than two leaves dissolves — `materialize` enforces that, so a
    // one-workroom "group" can never reach the live model.
    workroomSplits = session.workroomSplits.compactMap { saved in
      saved.materialize {
        liveSelection(TargetID(encoded: $0)?.sidebarID, in: projectStore.projects)
      }
    }
    // Sidebar terminal-subtree expansion (issue #30). Only for targets that actually came back —
    // an expand flag pointing at nothing would render an empty disclosure.
    // A held target's flag is kept for when it comes back; below two tabs it renders nothing.
    expandedTerminalTargets = Set(
      (session.expandedTargets ?? []).compactMap(TargetID.init(encoded:))
    )
    .intersection(restoredTargetIDs.union(deferredTargetSessions.keys))
    // Open Tabs view folds (#819), for the same targets.
    unfoldedOpenTargets = Set(
      (session.unfoldedOpenTargets ?? []).compactMap(TargetID.init(encoded:))
    )
    .intersection(restoredTargetIDs.union(deferredTargetSessions.keys))
    // The selected row folded by hand (story 70): only for the selection it was saved with, which
    // `reconcileWindow` has restored by now.
    foldedSelectedOpenTarget = session.foldedSelectedTarget.flatMap(TargetID.init(encoded:))
      .flatMap { $0 == selectedTargetID?.targetID ? $0 : nil }
    // Project groups folded in the Open Tabs view. A project no longer listed folds nothing.
    foldedOpenProjects = Set(session.foldedOpenProjects ?? [])

    // Agents tabs come back as any tab does, but only while their lab is on, and one to a window:
    // a host's layout another Mac wrote may have brought a second (#754).
    if agentsLab.isOn {
      closeAgentsTabs(keeping: terminals.agentsTab?.tabID)
    } else {
      closeAgentsTabs(keeping: nil)
    }
    // An older build's Agents page, as an Agents tab, now that the terminals are back: one this
    // window already restored is focused instead.
    if pendingRestoreAgentsTab {
      pendingRestoreAgentsTab = false
      showAgentsTab()
    }

    refreshSelectionHasTabs()

    scheduleSessionRecoveryAfterDisplay()
  }

  /// The places `session`'s tabs take in the title bar's row as they come back. One saved without them
  /// starts from the workroom tabs' order, each with its own tabs; none while tabs are grouped.
  private func savedFlatTabs(in session: WindowSession) -> [FlatTabSlot] {
    if let places = session.flatTabs {
      return places.compactMap { place in
        TargetID(encoded: place.target).map { .saved($0, key: place.key) }
      }
    }
    guard showsFlatTabs else { return [] }
    let keys = Dictionary(
      session.targets.compactMap { target in
        TargetID(encoded: target.targetID).map { ($0, target.tabs.map(\.key)) }
      }, uniquingKeysWith: { first, _ in first })
    return Self.orderedActiveTargets(persisted: workroomTabOrder, active: Set(keys.keys))
      .flatMap { id in (keys[id] ?? []).map { .saved(id, key: $0) } }
  }

  func scheduleSessionRecoveryAfterDisplay() {
    pendingSessionRecovery = true
    recoverSessionsAfterDisplayIfReady()
  }

  func windowDidDisplay() {
    hasDisplayedWindow = true
    applyRestoredFrame()
    restoredFrame = nil
    recoverSessionsAfterDisplayIfReady()
  }

  /// Twice: before display, so a window normally shows where it was, and at display, because
  /// SwiftUI can place a window only after its `.task` has run.
  func applyRestoredFrame() {
    guard let restoredFrame, let hostWindow, hostWindow.frame != restoredFrame else { return }
    hostWindow.setFrame(restoredFrame, display: true)
  }

  /// Restore can finish before or after the window's first visible update. Latch both events
  /// without a waiting task retaining a window that closed before display.
  private func recoverSessionsAfterDisplayIfReady() {
    guard hasDisplayedWindow, pendingSessionRecovery else { return }
    pendingSessionRecovery = false
    let terminals = terminals
    Task { [weak self] in
      guard let present = await self?.presentTargetPaths() else { return }
      await PersistentSessionRecovery.recover(in: terminals) { [weak self] in
        self?.reattachesLocally($0, present: present) ?? false
      }
    }
  }

  /// Once per app (`WorkroomLifecycle.sweptOrphanedSessions`), on the first full project listing:
  /// end the background sessions of
  /// workrooms that no longer exist (`PersistentSessionService.endOrphanedSessions`). "Exists"
  /// is the same resolver the restore above drops targets by, so a session is ended exactly when
  /// its workroom's panes would not come back. A remote workroom that is not reachable yet still
  /// resolves, so its sessions are kept.
  ///
  /// **Never from a test launch.** A fixture lists only its temp-directory projects, and the
  /// helpers it would ask are the developer's own Workroom Dev's on the shared bundle id, so every
  /// real session would look orphaned.
  ///
  /// It runs on an empty listing too, which is a window with no projects now (ADR 0077), so the
  /// standalone terminals a crash left behind are ended. That listing is only ever an accepted
  /// one (a failed read never reaches here), but a config that read as nothing must not end a
  /// project's sessions, so an empty listing ends standalone ones only (`sessionSurvivesSweep`).
  func endOrphanedSessionsOnce(
    in projects: [Project], isTestProcess: Bool = AppEnvironment.current.isTestProcess
  ) {
    guard !lifecycle.sweptOrphanedSessions, !isTestProcess else { return }
    lifecycle.sweptOrphanedSessions = true
    // Resolved against the project list as it is when the sessions are judged, not the listing
    // that triggered the sweep: a workroom added in between must not lose its first session.
    let listedNothing = projects.isEmpty
    Task {
      await PersistentSessionService.shared.endOrphanedSessions {
        self.sessionSurvivesSweep($0, listedNothing: listedNothing)
      }
    }
  }

  /// Whether the launch sweep spares the session tagged `tag`: its target is still here, or the
  /// listing was empty and the tag is not a Terminals-section row's (a standalone terminal's or a
  /// group's).
  func sessionSurvivesSweep(_ tag: String, in projects: [Project]) -> Bool {
    sessionSurvivesSweep(tag, listedNothing: projects.isEmpty)
  }

  private func sessionSurvivesSweep(_ tag: String, listedNothing: Bool) -> Bool {
    if sessionTagResolves(tag) { return true }
    guard listedNothing else { return false }
    // The Terminals section is known whatever the project listing says.
    return TargetID(encoded: tag)?.sidebarID?.isInTerminalsSection != true
  }

  /// Whether a session tagged `tag` belongs to a target that is still here, which the launch sweep
  /// spares: a listed root or workroom, or a row of the Terminals section, which is loaded before
  /// any window is (ADR 0077).
  func sessionTagResolves(_ tag: String) -> Bool {
    TargetID(encoded: tag).flatMap { sidebarID(for: $0) } != nil
  }

  /// Every helper session this window will or might reattach to: its open tabs, the remote targets
  /// it is holding back, its claimed-but-unapplied restore, and the rest of the saved session.
  /// "Stop Detached Terminals" spares all of them.
  var heldSessionIDs: Set<UUID> {
    var ids = terminals.allOwnedSessionIDs.union(projectStore.savedSessionIDs)
    for saved in deferredTargetSessions.values { ids.formUnion(saved.sessionIDs) }
    for saved in pendingSessionRestore?.targets ?? [] { ids.formUnion(saved.sessionIDs) }
    return ids
  }

  /// Whether `targetID`'s restored panes may reattach to this Mac's live sessions: a target that
  /// still exists, is local, and opens here (`TerminalPanes.materializeLivePersistentSessions`).
  /// Its path must be in `present` too (`presentTargetPaths`): the first load, which the restore
  /// runs in, reads config only and never flags a missing directory. The target is looked up live,
  /// so one that goes or moves during recovery stops reattaching.
  func reattachesLocally(_ targetID: TerminalTarget.ID, present: Set<String>) -> Bool {
    guard let target = terminalTarget(forID: targetID), !target.isMissing,
      target.remoteHost == nil
    else { return false }
    return present.contains(target.path)
  }

  /// Which of the held targets' local paths exist, stat-ed at once off the main actor, each under
  /// `reattachStatTimeout`: a path on a stalled mount reads as gone, so its panes start fresh
  /// shells. A target with no tabs, or one that only appears later, is not stat-ed and so doesn't
  /// reattach. A terminal group's starting folder is checked first, the same way, so a group on a
  /// stalled mount reattaches in "New terminals open in", as one whose folder is gone does.
  func presentTargetPaths() async -> Set<String> {
    await terminalsSection.checkStartingFolders(of: terminals.heldTargetIDs)
    let paths = Set(
      terminals.heldTargetIDs.compactMap { id -> String? in
        guard let target = terminalTarget(forID: id), !target.isMissing,
          target.remoteHost == nil
        else { return nil }
        return target.path
      })
    return await FolderPresence.existing(paths, timeout: reattachStatTimeout, stat: reattachStat)
  }

  /// `id`'s held-back session, about to be restored. The flat tabs' order is written down first, with
  /// the places its tabs then take (`FlatTabOrder.resolveSaved`).
  func takeDeferredSession(for id: TerminalTarget.ID) -> TargetSession? {
    guard deferredTargetSessions[id] != nil else { return nil }
    commitFlatTabOrder()
    return deferredTargetSessions.removeValue(forKey: id)
  }

  /// Restores `target`'s held-back session (`deferredTargetSessions`) once its workroom is
  /// reachable, before its first pane would open fresh.
  func restoreDeferredSession(for target: TerminalTarget) {
    guard target.remoteHost != nil, terminals.tabCount(forTargetID: target.id) == 0,
      let saved = takeDeferredSession(for: target.id)
    else { return }
    restoreTabs(saved, for: target)
    // `restore` focuses without notifying, so nothing else tells the inspector there are tabs.
    refreshSelectionHasTabs()
    markSessionDirty()
  }
}
