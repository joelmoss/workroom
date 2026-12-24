import AppKit
import WorkroomDomain
import WorkroomWire
import XCTest

@testable import Workroom

/// Unnamed terminal groups (#659, ADR 0077): splitting a standalone terminal, or dropping one
/// standalone terminal's row on another's, makes an unnamed group in its place, labelled by its
/// terminals' names; once it is down to one terminal across every window it dissolves back into a
/// standalone terminal there. A name keeps a group, and clearing it lets the rule apply again.
@MainActor
final class UnnamedTerminalGroupTests: XCTestCase {
  private let projects = ProjectStore()
  private let section = TerminalsSection()
  private let workroom = SidebarID.workroom(project: "/p", name: "a")
  /// Every retag of a moved terminal's session, in order: (session, tag).
  private var retags: [(UUID, String)] = []
  private var retagSucceeds = true
  /// What the daemon says of a session it wouldn't retag.
  private var ownership = SessionOwnership.owned
  /// Every session on this Mac ended, in order.
  private var ended: [UUID] = []

  override func setUp() async throws {
    try await super.setUp()
    projects.projects = [
      Project(
        path: "/p", vcs: "git",
        workrooms: [Workroom(name: "a", path: "/p/a", vcsName: "workroom/a", warnings: [])])
    ]
  }

  private func makeStore() -> AppStore {
    let store = AppStore(projectStore: projects, terminalsSection: section)
    store.confirmOnCloseOverrideForTesting = false
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    store.terminals.recordUnrecognizedTool = { _ in }
    store.terminals.recency = SwitcherRecency()
    store.terminals.sessionService = PersistentSessionService(
      probe: { .unhealthy(reason: "isolated") },
      ownership: { [weak self] _ in self?.ownership ?? .unreachable },
      retag: { [weak self] session, tag in
        guard let self, self.retagSucceeds else { return false }
        self.retags.append((session, tag))
        return true
      },
      endLocal: { [weak self] session in
        self?.ended.append(session)
        return true
      })
    return store
  }

  private var rows: [SidebarID] { section.entries.map(\.sidebarID) }

  private func tabs(_ store: AppStore, _ sid: SidebarID) -> [TerminalTab.ID] {
    store.target(for: sid).map { store.terminals.tabs(for: $0).map(\.id) } ?? []
  }

  /// A standalone terminal in `store`, selected, whose one terminal has session `session`.
  private func standalone(_ store: AppStore, session: UUID = UUID()) throws -> SidebarID {
    let anchor = store.selectedTargetID?.targetID
    let sid = try XCTUnwrap(section.addStandalone(after: anchor).sidebarID)
    _ = store.terminals.addTab(for: try XCTUnwrap(store.target(for: sid)), sessionID: session)
    store.selectedTargetID = sid
    return sid
  }

  private func isStandalone(_ sid: SidebarID?) -> Bool {
    if case .standalone = sid { return true }
    return false
  }

  private func isUnnamedGroup(_ sid: SidebarID?) -> Bool {
    guard case .terminalGroup = sid, let id = sid?.targetID, let group = section.group(id)
    else { return false }
    return group.name == nil
  }

  /// A group row's name: nil for anything else, or an unnamed group.
  private func groupName(_ sid: SidebarID?) -> String? {
    guard case .terminalGroup = sid, let id = sid?.targetID else { return nil }
    return section.group(id)?.name
  }

  private func settle() async { await section.regroupsSettled() }

  /// Makes the selected standalone terminal an unnamed group in its place, split in two.
  private func splitIntoGroup(_ store: AppStore) async throws {
    let id = try XCTUnwrap(store.selectedTargetID?.targetID)
    let converted = await section.convertToGroup(id)
    let group = try XCTUnwrap(converted)
    store.terminals.splitFocusedPane(
      for: try XCTUnwrap(store.terminalTarget(forID: group)), edge: .right)
    await settle()
  }

  // MARK: A split

  /// Value: protects=a standalone terminal made an unnamed group keeps its place, and closing
  /// one half returns exactly to one standalone terminal there (stories 19–20); fails_when=the
  /// split happens in place, the group lands elsewhere in the section or the title bar, the
  /// session keeps the old tag, or the close leaves a one-terminal group behind; why_new=#659;
  /// seam=AppStore over a shared section; no_claim=the row's drawing
  func testAGroupTakesAStandaloneTerminalsPlaceAndClosingAHalfReturnsToTheStart() async throws {
    let store = makeStore()
    let a = try standalone(store)
    let session = UUID()
    let s = try standalone(store, session: session)
    let b = try standalone(store)
    store.selectedTargetID = s
    let original = try XCTUnwrap(tabs(store, s).first)
    let titleBar = store.orderedWorkroomTargets().map(\.sid)
    XCTAssertEqual(rows, [a, s, b])
    let middle = try XCTUnwrap(titleBar.firstIndex(of: s))

    try await splitIntoGroup(store)

    let group = try XCTUnwrap(store.selectedTargetID)
    XCTAssertTrue(isUnnamedGroup(group), "\(group) is an unnamed group")
    XCTAssertEqual(rows, [a, group, b], "in the standalone terminal's place")
    XCTAssertEqual(tabs(store, group).count, 2)
    XCTAssertEqual(tabs(store, group).first, original, "the same terminal, then the new one")
    XCTAssertTrue(tabs(store, s).isEmpty)
    XCTAssertEqual(store.orderedWorkroomTargets().map(\.sid)[middle], group, "same title-bar slot")
    XCTAssertEqual(store.orderedWorkroomTargets().count, titleBar.count)
    XCTAssertEqual(retags.map(\.0), [session])
    XCTAssertEqual(retags.map(\.1), [try XCTUnwrap(group.targetID).encoded])
    let names = section.terminalNames(of: try XCTUnwrap(group.targetID))
    XCTAssertEqual(store.target(for: group)?.title, "Group 1", "numbered, never by its terminals")
    XCTAssertEqual(names.count, 2, "two terminals")

    store.closeCurrentTerminalTab()
    await settle()

    let back = try XCTUnwrap(store.selectedTargetID)
    XCTAssertTrue(isStandalone(back), "\(back) is standalone again")
    XCTAssertEqual(rows, [a, back, b], "in the group's place")
    XCTAssertEqual(tabs(store, back), [original], "the terminal that stayed")
    XCTAssertNil(section.group(try XCTUnwrap(group.targetID)), "the group has gone")
    XCTAssertEqual(store.orderedWorkroomTargets().map(\.sid)[middle], back)
    XCTAssertEqual(store.orderedWorkroomTargets().count, titleBar.count)
    XCTAssertEqual(retags.last?.0, session)
    XCTAssertEqual(retags.last?.1, try XCTUnwrap(back.targetID).encoded)
  }

  /// Value: protects=⌘D, ⌘⇧D and a pane's own split of a standalone terminal open another beside it
  /// and make no group (owner, 2026-12-24), ⌃⌘arrows cross between them, and closing one leaves the
  /// other; fails_when=a group is made, the new terminal isn't beside the split one on the side
  /// asked, focus can't cross, or a close lands elsewhere; seam=AppStore over a shared section;
  /// no_claim=the panes' drawing
  func testSplittingAStandaloneTerminalOpensAnotherBesideIt() async throws {
    let store = makeStore()
    let elsewhere = try standalone(store)
    let s = try standalone(store)
    let tab = try XCTUnwrap(tabs(store, s).first)

    store.splitFocusedRight()
    await settle()

    let right = try XCTUnwrap(store.selectedTargetID)
    XCTAssertTrue(rows.allSatisfy(isStandalone), "\(rows)")
    XCTAssertEqual(rows, [elsewhere, s, right], "its row below the split one's")
    XCTAssertEqual(tabs(store, s), [tab], "which stays as it was")
    XCTAssertEqual(tabs(store, right).count, 1)
    XCTAssertEqual(store.workroomSplits.map(\.tabIDs), [[s, right]])
    XCTAssertTrue(retags.isEmpty, "nothing moved")

    XCTAssertTrue(store.focusPane(.left))
    XCTAssertEqual(store.selectedTargetID, s)
    XCTAssertFalse(store.focusPane(.up), "nothing above")
    XCTAssertTrue(store.focusPane(.right))
    XCTAssertEqual(store.selectedTargetID, right)

    store.splitFocusedDown()
    let below = try XCTUnwrap(store.selectedTargetID)
    XCTAssertEqual(store.workroomSplits.map(\.tabIDs), [[s, right, below]])
    XCTAssertTrue(store.focusPane(.up))
    XCTAssertEqual(store.selectedTargetID, right)

    store.terminals.splitTab(tab, on: .left, for: try XCTUnwrap(store.target(for: s)))
    let left = try XCTUnwrap(store.selectedTargetID)
    XCTAssertEqual(store.workroomSplits.map(\.tabIDs), [[left, s, right, below]])

    // From a place outside the split, straight to one half: the close stays in the split.
    for sid in [left, below] { store.removeWorkroomSplitMember(sid) }
    store.selectedTargetID = elsewhere
    store.selectedTargetID = right
    store.closeCurrentTerminalTab()
    await settle()
    XCTAssertEqual(store.selectedTargetID, s)
    XCTAssertTrue(store.workroomSplits.isEmpty)
    XCTAssertEqual(tabs(store, s), [tab])
  }

  /// With no room beside it, a split of a standalone terminal opens nothing and leaves no row.
  func testSplittingAStandaloneTerminalWithNoRoomOpensNothing() throws {
    let store = makeStore()
    let s = try standalone(store)
    store.workroomPaneSpace = CGRect(x: 0, y: 0, width: 400, height: 900)

    store.splitFocusedRight()

    XCTAssertEqual(rows, [s])
    XCTAssertEqual(store.selectedTargetID, s)
    XCTAssertTrue(store.workroomSplits.isEmpty)
  }

  /// The old id is rewritten to the group wherever this window had it: a side-by-side split and
  /// the back/forward history.
  func testTheGroupTakesTheStandaloneTerminalsPlaceInASplitAndHistory() async throws {
    let store = makeStore()
    store.selectedTargetID = workroom
    store.ensureInitialTerminal(for: try XCTUnwrap(store.selectedTarget))
    let s = try standalone(store)
    let tab = try XCTUnwrap(tabs(store, s).first)
    store.selectedTargetID = workroom
    XCTAssertTrue(store.insertWorkroomSplit(s, beside: workroom, edge: .right))
    store.selectedTargetID = s
    store.recordCurrentLocation()
    XCTAssertTrue(store.history.entries.contains { $0.target == s })

    try await splitIntoGroup(store)

    let group = try XCTUnwrap(store.selectedTargetID)
    XCTAssertTrue(isUnnamedGroup(group))
    XCTAssertTrue(store.workroomSplits.contains { $0.contains(group) }, "in the split")
    XCTAssertFalse(store.workroomSplits.contains { $0.contains(s) })
    XCTAssertTrue(store.workroomSplits.contains { $0.contains(workroom) })
    XCTAssertFalse(store.history.entries.contains { $0.target == s })
    XCTAssertTrue(store.history.entries.contains { $0.target == group && $0.tab == tab })
  }

  /// A terminal whose session can't be retagged isn't moved into a group.
  func testAStandaloneTerminalThatCannotMoveStaysAsItWas() async throws {
    let store = makeStore()
    let s = try standalone(store)
    retagSucceeds = false

    let group = await section.convertToGroup(try XCTUnwrap(s.targetID))
    XCTAssertNil(group)

    XCTAssertEqual(rows, [s])
    XCTAssertEqual(store.selectedTargetID, s)
    XCTAssertEqual(tabs(store, s).count, 1)
  }

  /// One not opened since the daemon restarted has no session to retag, and is moved.
  func testAStandaloneTerminalThatHasNotStartedJoinsAGroup() async throws {
    let store = makeStore()
    let s = try standalone(store)
    let moved = tabs(store, s)
    retagSucceeds = false
    ownership = .notOwned

    let made = await section.convertToGroup(try XCTUnwrap(s.targetID))

    let group = try XCTUnwrap(made?.sidebarID)
    XCTAssertEqual(rows, [group])
    XCTAssertEqual(tabs(store, group), moved)
  }

  /// Value: protects=a tab not opened since the daemon restarted takes the new target's tag as soon
  /// as a regroup tags it (it may open before the regroup ends), and gets the old one back when a
  /// later tab stops the regroup, even with the daemon gone by then; fails_when=only the hand-off
  /// writes the tag, or the undo needs the daemon's answer: a shell started then would be another
  /// target's, whose end would end it; why_new=#1005; seam=the daemon's answers; no_claim=the
  /// daemon's own handling.
  func testARegroupThatStopsGivesAnUnopenedTabItsTagBack() async throws {
    let store = makeStore()
    let s = try standalone(store)
    let id = try XCTUnwrap(s.targetID)
    let target = try XCTUnwrap(store.target(for: s))
    let tab = try XCTUnwrap(tabs(store, s).first)
    let second = store.terminals.addTab(for: target, sessionID: UUID()).id
    let newID = TargetID.terminalGroup(UUID())
    func tag(_ tab: TerminalTab.ID) -> String? {
      store.terminals.surface(of: tab)?.attachment.metadata
        .first { $0.key == SessionMetadataKey.workroom }?.value
    }
    retagSucceeds = false
    ownership = .notOwned

    let tagged = await store.retagTerminals(forTargetID: id, as: newID)
    XCTAssertTrue(tagged)
    XCTAssertEqual([tag(tab), tag(second)], [newID.encoded, newID.encoded])
    _ = await store.retagTerminals(forTargetID: id, as: id)
    XCTAssertEqual([tag(tab), tag(second)], [id.encoded, id.encoded])

    // The daemon answers for the first tab, then goes.
    var answers = [SessionOwnership.notOwned]
    store.terminals.sessionService = PersistentSessionService(
      probe: { .unhealthy(reason: "isolated") },
      ownership: { _ in answers.popLast() ?? .unreachable },
      retag: { _, _ in false })
    let stopped = await store.retagTerminals(forTargetID: id, as: newID)

    XCTAssertFalse(stopped)
    XCTAssertEqual([tag(tab), tag(second)], [id.encoded, id.encoded])
  }

  /// Value: protects=the same across two terminals: the first, not opened yet, has taken the new
  /// group's tag when the daemon goes before the second's; fails_when=the undo asks the daemon, and
  /// the first keeps the tag of a group that was never made, whose shell a later launch would end;
  /// seam=TerminalsSection.groupStandalone; no_claim=that launch's sweep.
  func testAGroupingTheDaemonStopsGivesTheFirstTerminalItsTagBack() async throws {
    let store = makeStore()
    let first = try standalone(store)
    let second = try standalone(store)
    let tab = try XCTUnwrap(tabs(store, first).first)
    var answers = [SessionOwnership.notOwned]
    store.terminals.sessionService = PersistentSessionService(
      probe: { .unhealthy(reason: "isolated") },
      ownership: { _ in answers.popLast() ?? .unreachable },
      retag: { _, _ in false })

    let group = await section.groupStandalone(
      try XCTUnwrap(second.targetID), onto: try XCTUnwrap(first.targetID), named: "Pair")

    XCTAssertNil(group)
    XCTAssertTrue(answers.isEmpty, "the first was tagged before the daemon went")
    XCTAssertEqual(rows, [first, second])
    XCTAssertEqual(
      store.terminals.surface(of: tab)?.attachment.metadata
        .first { $0.key == SessionMetadataKey.workroom }?.value,
      first.targetID?.encoded)
  }

  /// ⌘D in a workroom splits in place, as it always has.
  func testSplittingAWorkroomIsUnchanged() async throws {
    let store = makeStore()
    store.selectedTargetID = workroom
    store.ensureInitialTerminal(for: try XCTUnwrap(store.selectedTarget))

    store.splitFocusedRight()
    await settle()

    XCTAssertTrue(rows.isEmpty)
    XCTAssertEqual(tabs(store, workroom).count, 2)
  }

  // MARK: Counting across windows

  /// Value: protects=an unnamed group counts its terminals across every window before it goes
  /// (story 27), and the terminal left becomes standalone in the window that holds it;
  /// fails_when=one window's close dissolves a group another window still has terminals in, or
  /// the survivor's window isn't the one given the standalone terminal; why_new=#659;
  /// seam=two AppStores over one section; no_claim=raising the holder
  func testAnUnnamedGroupCountsItsTerminalsAcrossWindows() async throws {
    let first = makeStore()
    let second = makeStore()
    _ = try standalone(first)
    try await splitIntoGroup(first)
    let group = try XCTUnwrap(first.selectedTargetID)
    XCTAssertTrue(isUnnamedGroup(group))
    second.selectedTargetID = group
    second.ensureInitialTerminal(for: try XCTUnwrap(second.selectedTarget))
    let survivor = try XCTUnwrap(tabs(second, group).first)

    first.closeCurrentTerminalTab()
    await settle()
    XCTAssertEqual(rows, [group], "two terminals left, one in each window: still a group")

    first.closeCurrentTerminalTab()
    await settle()

    let back = try XCTUnwrap(rows.first)
    XCTAssertEqual(rows.count, 1)
    XCTAssertTrue(isStandalone(back))
    XCTAssertEqual(tabs(second, back), [survivor], "standalone in the window that holds it")
    XCTAssertTrue(tabs(first, back).isEmpty)
    XCTAssertEqual(second.selectedTargetID, back)
  }

  /// A window closing takes its terminals out of the count.
  func testClosingAWindowCountsItsGroupTerminalsOut() async throws {
    let first = makeStore()
    var second: AppStore? = makeStore()
    _ = try standalone(first)
    try await splitIntoGroup(first)
    let group = try XCTUnwrap(first.selectedTargetID)
    second?.selectedTargetID = group
    second?.ensureInitialTerminal(for: try XCTUnwrap(second?.selectedTarget))
    first.closeCurrentTerminalTab()
    await settle()
    XCTAssertEqual(rows, [group])

    await second?.endStandaloneTerminalsOnClose()
    second = nil
    await settle()

    XCTAssertEqual(rows.count, 1)
    XCTAssertTrue(isStandalone(rows.first))
    XCTAssertEqual(first.selectedTargetID, rows.first)
  }

  /// Value: protects=closing a window ends its own terminals in a group, and only those
  /// (ADR 0077: a window's close takes its group terminals with it); fails_when=the closed
  /// window's group sessions keep running in workroomd with no tab, or another window's terminals
  /// in the same group are ended too; why_new=#664 review 4643317392; seam=two AppStores over one
  /// section, the session service's local end; no_claim=the daemon's kill
  func testClosingAWindowEndsItsOwnGroupSessionsAndNoOthers() async throws {
    let first = makeStore()
    var second: AppStore? = makeStore()
    let kept = UUID()
    _ = try standalone(first, session: kept)
    try await splitIntoGroup(first)
    let group = try XCTUnwrap(first.selectedTargetID)
    let target = try XCTUnwrap(second?.target(for: group))
    let mine = [UUID(), UUID()]
    for session in mine { _ = second?.terminals.addTab(for: target, sessionID: session) }
    second?.selectedTargetID = group
    ended = []

    await second?.endStandaloneTerminalsOnClose()
    second = nil
    await settle()

    XCTAssertEqual(Set(ended), Set(mine), "the closed window's group terminals end")
    XCTAssertFalse(ended.contains(kept), "the other window's terminal in the group runs on")
    XCTAssertEqual(rows, [group])
    XCTAssertEqual(tabs(first, group).count, 2)
  }

  /// A quit's close ends no group terminal: they come back at the next launch.
  func testAQuitsCloseEndsNoGroupSession() async throws {
    let store = makeStore()
    _ = try standalone(store, session: UUID())
    try await splitIntoGroup(store)
    ended = []
    WindowRegistry.shared.isTerminating = true
    defer { WindowRegistry.shared.isTerminating = false }

    await store.endStandaloneTerminalsOnClose()

    XCTAssertTrue(ended.isEmpty)
  }

  // MARK: Popped-out panes

  /// Value: protects=a group down to one terminal that is popped out keeps it (#664 review
  /// 4637800228): a popped-out pane can't be moved in place, so the group stays rather than
  /// dissolve around it; fails_when=the group's row becomes a standalone terminal holding nothing
  /// while the popped-out terminal stays under the gone group; why_new=#664 review; seam=AppStore;
  /// no_claim=the detached window
  func testAGroupDownToAPoppedOutTerminalKeepsIt() async throws {
    let store = makeStore()
    let session = UUID()
    _ = try standalone(store, session: session)
    try await splitIntoGroup(store)
    let group = try XCTUnwrap(store.selectedTargetID)
    let target = try XCTUnwrap(store.target(for: group))
    let all = store.terminals.allTabs(for: target).map(\.id)
    XCTAssertEqual(all.count, 2)
    let popped = all[0]
    store.terminals.detachPane(popped, for: target, at: .zero)
    XCTAssertTrue(store.terminals.detachedTabIDs.contains(popped))
    retags = []

    store.closeCurrentTerminalTab()
    await settle()

    XCTAssertEqual(rows, [group], "the group stays, its row holding the popped-out terminal")
    XCTAssertEqual(store.terminals.allTabs(for: target).map(\.id), [popped])
    XCTAssertTrue(retags.isEmpty, "its session keeps the group's tag")
  }

  // MARK: Dropping a row on a row

  /// Value: protects=dropping one standalone terminal's row on another's makes an unnamed group
  /// of the two in the destination's place (story 21); fails_when=either terminal is lost, the
  /// dropped row stays, or the order of their tabs is wrong; why_new=#659; seam=AppStore;
  /// no_claim=the drag gesture
  func testDroppingAStandaloneRowOnAnotherMakesAGroup() async throws {
    let store = makeStore()
    let a = try standalone(store)
    let b = try standalone(store)
    let c = try standalone(store)
    let aTab = try XCTUnwrap(tabs(store, a).first)
    let cTab = try XCTUnwrap(tabs(store, c).first)
    store.selectedTargetID = c

    store.askGroupName = { _ in "Ops" }
    await store.dropStandalone(c, onto: a)
    await settle()

    let group = try XCTUnwrap(rows.first)
    XCTAssertEqual(groupName(group), "Ops", "it takes the name the user gave, not a made-up one")
    XCTAssertEqual(rows, [group, b])
    XCTAssertEqual(tabs(store, group), [aTab, cTab], "the dropped terminal joins second")
    XCTAssertEqual(store.selectedTargetID, group)
    XCTAssertEqual(store.orderedWorkroomTargets().map(\.sid).filter { $0 == group }.count, 1)
  }

  /// Each terminal stays in the window that holds it; the group spans both.
  func testDroppingARowHeldByAnotherWindowGroupsAcrossWindows() async throws {
    let first = makeStore()
    let second = makeStore()
    let a = try standalone(first)
    let b = try standalone(second)

    await second.dropStandalone(b, onto: a)
    await settle()

    let group = try XCTUnwrap(rows.first)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(groupName(group), "Group 1", "the suggested name, taken")
    XCTAssertEqual(tabs(first, group).count, 1)
    XCTAssertEqual(tabs(second, group).count, 1)
    XCTAssertEqual(first.selectedTargetID, group)
    XCTAssertEqual(second.selectedTargetID, group)
  }

  /// Dropping a row on itself, or on a group, makes nothing here.
  func testDroppingARowOnItselfDoesNothing() async throws {
    let store = makeStore()
    let a = try standalone(store)

    await store.dropStandalone(a, onto: a)
    await settle()

    XCTAssertEqual(rows, [a])
  }

  /// Value: protects=a drop that would make a group asks its name, offering the next "Group N"
  /// free, and Cancel (or an empty name) drops nothing; fails_when=a group is made unasked, or the
  /// suggestion repeats a name in use; why_new=owner, 2026-11-26; seam=AppStore.askGroupName;
  /// no_claim=the alert itself.
  func testCancellingTheNameDropsNothing() async throws {
    let store = makeStore()
    _ = store.newTerminalGroup(named: "Group 1")
    let a = try standalone(store)
    let b = try standalone(store)
    var suggested: [String] = []
    store.askGroupName = {
      suggested.append($0)
      return nil
    }

    let dropped = await store.dropRow(.standalone(b), onto: a)
    await settle()

    XCTAssertFalse(dropped)
    XCTAssertEqual(suggested, ["Group 2"], "asked once, past the group already called Group 1")
    XCTAssertEqual(rows.filter { $0 == a || $0 == b }, [a, b], "both stay where they were")
    XCTAssertEqual(rows.count, 3, "no group made")
  }

  /// Value: protects=a standalone terminal's row dropped on another's groups them, the drag
  /// gesture's model (#659 AC 2), and a group's row is somewhere it joins instead (#652);
  /// fails_when=a row groups with itself, or a drop on a group's row is refused;
  /// why_new=#659 left the gesture open; seam=AppStore; no_claim=hit-testing the pointer.
  func testAStandaloneRowDropsOnAnotherStandaloneRowToGroupThem() async throws {
    let store = makeStore()
    let a = try standalone(store)
    let b = try standalone(store)
    let named = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))

    XCTAssertTrue(store.canDropRow(.standalone(b), onto: a))
    XCTAssertFalse(store.canDropRow(.standalone(a), onto: a))
    XCTAssertTrue(store.canDropRow(.standalone(a), onto: named), "it joins the group (#652)")

    let dropped = await store.dropRow(.standalone(b), onto: a)
    XCTAssertTrue(dropped)
    await settle()

    XCTAssertEqual(groupName(rows.first), "Group 1")
    XCTAssertEqual(rows.count, 2)
  }

  // MARK: Names

  /// Value: protects=a name keeps a group, and clearing it makes the group unnamed again,
  /// dissolving at once when it holds one terminal (story 25); fails_when=a cleared one-terminal
  /// group stays, or a cleared two-terminal group goes; why_new=#659; seam=AppStore;
  /// no_claim=the inline field
  func testClearingANameMakesTheGroupUnnamedAgain() async throws {
    let store = makeStore()
    let named = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let one = try XCTUnwrap(tabs(store, named).first)
    await settle()
    XCTAssertEqual(rows, [named], "named, it stays with one terminal")

    store.renameTerminalGroup(named, to: "  ")
    await settle()

    let back = try XCTUnwrap(rows.first)
    XCTAssertEqual(rows.count, 1)
    XCTAssertTrue(isStandalone(back), "one terminal: it dissolves at once")
    XCTAssertEqual(tabs(store, back), [one])
    XCTAssertEqual(store.selectedTargetID, back)
  }

  func testClearingANameOfAGroupWithTwoTerminalsKeepsItUnnamed() async throws {
    let store = makeStore()
    let sid = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    store.newTerminalInSelectedTarget()

    store.renameTerminalGroup(sid, to: "")
    await settle()

    XCTAssertEqual(rows, [sid])
    XCTAssertTrue(isUnnamedGroup(sid))
    XCTAssertEqual(try XCTUnwrap(store.target(for: sid)).title, "Group 1", "cleared: numbered")

    store.renameTerminalGroup(sid, to: "Servers")
    store.closeCurrentTerminalTab()
    await settle()
    XCTAssertEqual(rows, [sid], "named again, it keeps")
  }

  func testClearingANameOfAnEmptyGroupRemovesIt() async throws {
    let store = makeStore()
    let sid = try XCTUnwrap(section.addGroup(named: "Ops").sidebarID)

    store.renameTerminalGroup(sid, to: "")
    await settle()

    XCTAssertTrue(rows.isEmpty)
  }

  // MARK: The launch prune

  /// Value: protects=the launch's prune of rows nothing restored applies the unnamed rule: none
  /// held goes, one held becomes standalone; fails_when=an empty unnamed group lingers, or a
  /// one-terminal one stays a group; why_new=#659 over #658's prune; seam=the section with a
  /// registered window; no_claim=ending the pruned sessions
  func testTheLaunchPruneSettlesUnnamedGroups() async throws {
    let store = makeStore()
    let empty = try XCTUnwrap(section.addGroup(named: nil).sidebarID)
    let one = try XCTUnwrap(section.addGroup(named: nil).sidebarID)
    let tab = store.terminals.addTab(for: try XCTUnwrap(store.target(for: one))).id
    let two = try XCTUnwrap(section.addGroup(named: nil).sidebarID)
    for _ in 0..<2 { _ = store.terminals.addTab(for: try XCTUnwrap(store.target(for: two))) }

    let pruned = section.pruneUnheld()
    await settle()

    XCTAssertEqual(pruned, [empty.targetID].compactMap { $0 })
    XCTAssertEqual(rows.count, 2)
    XCTAssertTrue(isStandalone(rows.first))
    XCTAssertEqual(tabs(store, try XCTUnwrap(rows.first)), [tab])
    XCTAssertEqual(rows.last, two)
  }
}
