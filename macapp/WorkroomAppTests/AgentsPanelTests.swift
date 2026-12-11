import AppKit
import DaemonConnection
import WorkroomDomain
import XCTest

@testable import Workroom

/// The Agents panel (#764): its global shortcut exists only with the Agents lab on; it opens and
/// closes as the controller says; its keys choose, open, answer and close; and its preview reads
/// the chosen session's screen, one read at a time, only while the panel is up.
@MainActor
final class AgentsPanelTests: XCTestCase {
  typealias F = AgentFixtures

  private let permission = UUID()
  private let working = UUID()
  private let finished = UUID()

  // MARK: Fixtures

  private func sessions() -> [AgentSession] {
    [
      F.session(
        id: permission, blocked: [F.record(.blocked, kind: .permission)],
        agent: ProgramStatusAgent(program: "claude", title: "Fix the flaky login test"),
        held: ProgramStatusHeld(id: "h", tool: "Bash", summary: "npm test")),
      F.session(
        id: working, working: true,
        agent: ProgramStatusAgent(program: "claude", title: "Rate limiter backoff tests")),
      F.session(
        id: finished, done: F.record(.done, message: "3 files changed"),
        agent: ProgramStatusAgent(program: "claude", title: "SwitcherRail snapshot flake")),
    ]
  }

  /// A model over `sessions()`, opened, its reads and answers counted.
  private func openedModel(
    capture: SpyCapture = SpyCapture(), answers: SpyAnswering = SpyAnswering()
  ) -> AgentsPanelModel {
    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    let preview = AgentsPanelPreview(capturer: capture)
    preview.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
    let model = AgentsPanelModel(list: list, preview: preview)
    let known = Dictionary(uniqueKeysWithValues: sessions().map { ($0.id, $0) })
    model.session = { known[$0] }
    model.answerer = { answers }
    model.ticker = AgentsTicker(sleep: { try await Task.sleep(for: .seconds(3600)) })
    model.followsTabs = false
    model.opened()
    list.update(rows: sessions().map { F.row($0) })
    model.repair()
    return model
  }

  private func until(_ condition: () -> Bool) async {
    for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
  }

  // MARK: The shortcut

  /// Value: protects=⌥⌘A is the Agents panel's global shortcut only while the lab is on, so with it
  /// off the key reaches the terminal and nothing is registered; fails_when=an off lab still binds
  /// or matches ⌥⌘A, or the action leaves the global group; seam=ShortcutTable(agentsLab:)
  func testTheAgentsPanelShortcutIsGlobalAndExistsOnlyWithTheLab() {
    let chord = KeyChord.key("a", [.command, .option])
    let off = ShortcutTable(overrides: [:], agentsLab: false)
    let on = ShortcutTable(overrides: [:], agentsLab: true)

    XCTAssertTrue(ShortcutAction.agentsPanel.isGlobal)
    XCTAssertEqual(ShortcutAction.agentsPanel.group, .global)
    XCTAssertNil(off.binding(for: .agentsPanel), "nothing to register with the lab off")
    XCTAssertFalse(off.isAvailable(.agentsPanel), "Settings doesn't list it")
    XCTAssertNil(off.match(chord))
    XCTAssertFalse(off.isReserved(chord))

    XCTAssertEqual(on.binding(for: .agentsPanel), .chord(chord))
    XCTAssertEqual(on.match(chord), ShortcutMatch(.agentsPanel))
    XCTAssertTrue(on.isAvailable(.agentsPanel))
  }

  /// Value: protects=turning the lab on or off re-registers the global hotkeys, so ⌥⌘A comes and
  /// goes with it, and a rebinding or removal in Settings sticks; fails_when=the registry doesn't
  /// announce the change; seam=Shortcuts.setAgentsLab / .shortcutsGlobalsChanged
  func testTheLabSwitchReRegistersTheGlobalShortcuts() {
    let name = "AgentsPanelTests.\(UUID().uuidString)"
    let suite = UserDefaults(suiteName: name)!
    defer { suite.removePersistentDomain(forName: name) }
    let registry = Shortcuts(suite: suite, systemSettings: { [:] })

    let on = expectation(forNotification: .shortcutsGlobalsChanged, object: nil)
    registry.setAgentsLab(true)
    wait(for: [on], timeout: 1)
    XCTAssertEqual(registry.table.chord(for: .agentsPanel), .key("a", [.command, .option]))

    registry.set(.chord(.key("j", [.command, .option])), for: .agentsPanel)
    XCTAssertEqual(registry.table.chord(for: .agentsPanel), .key("j", [.command, .option]))
    registry.unset(.agentsPanel)
    XCTAssertNil(registry.table.binding(for: .agentsPanel), "removable in Settings")
    registry.reset(.agentsPanel)

    let off = expectation(forNotification: .shortcutsGlobalsChanged, object: nil)
    registry.setAgentsLab(false)
    wait(for: [off], timeout: 1)
    XCTAssertNil(registry.table.binding(for: .agentsPanel))
  }

  /// The availability probe registers under an id none of the three global shortcuts use, so it
  /// never steals the Agents panel's hotkey (id 3) for a moment.
  func testTheProbeIdIsNoGlobalShortcutsOwn() {
    XCTAssertFalse([1, 2, 3].contains(GlobalHotkey.probeID))
  }

  /// While the panel is key, Close Tab closes it, its own shortcut reaches its menu item, and every
  /// other Workroom shortcut is held back from the workroom behind it.
  func testWorkroomShortcutsWhileThePanelIsKey() {
    XCTAssertEqual(AgentsPanelController.keyEquivalent(.closeTab), .close)
    XCTAssertEqual(AgentsPanelController.keyEquivalent(.agentsPanel), .pass)
    for action in [ShortcutAction.run, .newTerminal, .splitRight, .commit] {
      XCTAssertEqual(AgentsPanelController.keyEquivalent(action), .swallow, "\(action)")
    }
  }

  // MARK: The window's place

  func testThePanelSitsCentredNearTheTopAndFitsASmallScreen() {
    let big = NSRect(x: 0, y: 0, width: 1728, height: 1080)
    let frame = AgentsPanelController.slabFrame(in: big)
    XCTAssertEqual(frame.size, AgentsPanelController.size)
    XCTAssertEqual(frame.midX, big.midX, accuracy: 1)
    XCTAssertEqual(frame.maxY, big.maxY - 108, accuracy: 1, "a tenth of the way down")

    let small = NSRect(x: 100, y: 50, width: 800, height: 600)
    let fitted = AgentsPanelController.slabFrame(in: small)
    XCTAssertLessThanOrEqual(fitted.width, small.width)
    XCTAssertTrue(small.contains(fitted), "\(fitted) in \(small)")
  }

  // MARK: Opening and closing

  /// Value: protects=the panel opens only with the lab on, ⌥⌘A toggles it, and choosing a row closes
  /// it only once its terminal opened; fails_when=it opens with the lab off, or a row it can't
  /// open closes it; seam=AgentsPanelController(showsWindow: false)
  func testThePanelOpensWithTheLabAndClosesOnceARowOpens() {
    let model = openedModel()
    model.closed()
    let controller = AgentsPanelController(model: model)
    controller.showsWindow = false
    controller.followsLab = false
    var lab = false
    controller.labIsOn = { lab }

    controller.toggle()
    XCTAssertFalse(controller.isOpen, "nothing while Agents is off in Labs")

    lab = true
    controller.toggle()
    XCTAssertTrue(controller.isOpen)
    XCTAssertTrue(model.isOpen)
    controller.toggle()
    XCTAssertFalse(controller.isOpen, "⌥⌘A again closes it")
    XCTAssertFalse(model.isOpen)

    controller.show()
    var opened: [UUID] = []
    var canOpen = false
    controller.opener = { id in
      opened.append(id)
      return canOpen
    }
    controller.choose(permission)
    XCTAssertTrue(controller.isOpen, "a row that can't be opened leaves the panel up")
    canOpen = true
    controller.choose(permission)
    XCTAssertFalse(controller.isOpen)
    XCTAssertEqual(opened, [permission, permission])
  }

  /// Opening starts clean: an empty filter, every group open (Ended starts folded in the
  /// tab), the first row chosen; closing stops the ticker and the preview.
  func testOpeningChoosesTheFirstRowAndClosingStopsEverything() async {
    let capture = SpyCapture()
    let model = openedModel(capture: capture)
    XCTAssertEqual(model.selected, permission, "the first row shown")
    XCTAssertTrue(model.list.collapsed.isEmpty, "no group folded")
    XCTAssertTrue(model.ticker.isTicking)
    await until { capture.asked.count == 1 }
    XCTAssertEqual(capture.asked, [permission])

    model.closed()
    XCTAssertFalse(model.ticker.isTicking)
    XCTAssertNil(model.preview.session)
    XCTAssertFalse(model.isOpen)
  }

  // MARK: Keys

  /// Value: protects=↑↓ choose, ↩ goes to the chosen terminal, Escape closes, and the preview
  /// follows the choice; fails_when=a key moves past the ends, ↩ opens another row, or the preview
  /// stays on the last row; seam=AgentsPanelModel.handle
  func testArrowsChooseReturnOpensAndEscapeCloses() async {
    let capture = SpyCapture()
    let model = openedModel(capture: capture)
    XCTAssertEqual(model.handle(.up), .handled)
    XCTAssertEqual(model.selected, permission, "the top stays the top")
    XCTAssertEqual(model.handle(.down), .handled)
    XCTAssertEqual(model.selected, working)
    XCTAssertEqual(model.preview.session, working, "the preview follows the choice")
    XCTAssertEqual(model.handle(.down), .handled)
    XCTAssertEqual(model.handle(.down), .handled)
    XCTAssertEqual(model.selected, finished, "the bottom stays the bottom")
    XCTAssertEqual(model.handle(.return), .open(finished))
    XCTAssertEqual(model.handle(.escape), .close)
    await until { capture.asked.contains(finished) }
    XCTAssertEqual(capture.asked.last, finished)
  }

  /// Value: protects=1–3 answer the chosen row while the user chooses, but type into the filter
  /// once they type, so a filter for "v2" never answers; ↓ chooses again; fails_when=a digit typed
  /// into the filter answers, or one pressed while choosing types; seam=AgentsPanelModel.handle
  func testDigitsAnswerWhileChoosingAndTypeWhileTyping() {
    let answers = SpyAnswering()
    let model = openedModel(answers: answers)
    XCTAssertEqual(model.handle(.digit(1)), .handled)
    XCTAssertEqual(answers.sent.map(\.decision), [.allow])

    XCTAssertEqual(model.handle(.text("f")), .pass, "the field types it")
    model.filter = "f"
    XCTAssertTrue(model.isTyping)
    XCTAssertEqual(model.handle(.digit(3)), .pass, "typed, not answered")
    XCTAssertEqual(answers.sent.count, 1)

    model.filter = ""
    XCTAssertEqual(model.handle(.down), .handled)
    XCTAssertEqual(model.handle(.up), .handled)
    XCTAssertFalse(model.isTyping)
    XCTAssertEqual(model.handle(.digit(2)), .handled)
    XCTAssertEqual(answers.sent.map(\.decision), [.allow, .deny], "Allow, then Deny (no Always)")
  }

  /// Value: protects=Escape with the request's popover up takes the popover down and keeps the
  /// panel, and moving the choice takes it down too; fails_when=Escape closes the panel over its
  /// own popover, or the popover follows another row; seam=AgentsPanelModel.showsRequestDetail
  func testEscapeTakesDownTheRequestsPopoverBeforeClosing() {
    let model = openedModel()
    model.showsRequestDetail = true
    XCTAssertEqual(model.handle(.escape), .handled, "the popover goes, the panel stays")
    XCTAssertFalse(model.showsRequestDetail)
    XCTAssertEqual(model.handle(.escape), .close)

    model.showsRequestDetail = true
    XCTAssertEqual(model.handle(.down), .handled)
    XCTAssertFalse(model.showsRequestDetail, "another row's request isn't up")
  }

  /// Value: protects=the panel stays up while a window of its own (the request's popover) has the
  /// keyboard, and closes when any other window takes it; fails_when=clicking into the popover
  /// closes the panel; seam=AgentsPanelController.window(_:belongsTo:)
  func testAPopoversWindowBelongsToThePanel() {
    func window() -> NSWindow {
      NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless],
        backing: .buffered, defer: true)
    }
    let panel = window()
    let popover = window()
    let elsewhere = window()
    panel.addChildWindow(popover, ordered: .above)
    defer { panel.removeChildWindow(popover) }
    XCTAssertTrue(AgentsPanelController.window(panel, belongsTo: panel))
    XCTAssertTrue(AgentsPanelController.window(popover, belongsTo: panel))
    XCTAssertFalse(AgentsPanelController.window(elsewhere, belongsTo: panel))
    XCTAssertFalse(AgentsPanelController.window(panel, belongsTo: popover))
  }

  /// A filter that hides the chosen row chooses the first row it shows.
  func testTheChoiceFollowsTheFilter() {
    let model = openedModel()
    _ = model.handle(.down)
    XCTAssertEqual(model.selected, working)
    model.filter = "snapshot"
    XCTAssertEqual(model.shownRows.map(\.id), [finished])
    XCTAssertEqual(model.selected, finished)
    model.filter = ""
    XCTAssertEqual(model.selected, finished, "kept while it is shown")
  }

  // MARK: The preview

  /// Value: protects=the chosen session's screen is read at once, then again only after the last
  /// read answered and the interval passed: one read in flight, never faster; fails_when=reads
  /// overlap or run ahead of the interval; seam=AgentsPanelPreview.sleep
  func testThePreviewReadsOnceASecondOneAtATime() async {
    let capture = SpyCapture()
    capture.replies[working] = "line 1\nline 2\n\n"
    let steps = Steps()
    let preview = AgentsPanelPreview(capturer: capture, interval: .seconds(1))
    preview.sleep = { duration in
      XCTAssertEqual(duration, .seconds(1))
      try await steps.sleep()
    }
    let session = sessions()[1]
    preview.follow(session)
    await until { steps.waiting == 1 }
    XCTAssertEqual(capture.asked.count, 1)
    XCTAssertEqual(preview.screen, .text("line 1\nline 2"), "trailing blank lines dropped")

    preview.follow(session)
    XCTAssertEqual(capture.asked.count, 1, "following it again reads nothing more")
    steps.step()
    await until { capture.asked.count == 2 && steps.waiting == 1 }
    XCTAssertEqual(capture.asked.count, 2)

    preview.stop()
    steps.step()
    try? await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(capture.asked.count, 2, "nothing read once stopped")
    steps.drain()
  }

  /// Value: protects=a read that answers after the choice moved on is dropped, never shown under
  /// the new session's header; fails_when=the old screen lands on the new row;
  /// seam=AgentsPanelPreview.follow
  func testALateReadForTheLastChoiceIsDropped() async {
    let capture = SpyCapture()
    capture.replies[permission] = "old"
    capture.replies[working] = "new"
    capture.holds = true
    let preview = AgentsPanelPreview(capturer: capture)
    preview.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
    preview.follow(sessions()[0])
    await until { capture.pending.count == 1 }
    preview.follow(sessions()[1])
    await until { capture.pending.count == 2 }
    capture.release()
    await until { preview.screen != .loading }
    XCTAssertEqual(preview.screen, .text("new"))
    XCTAssertEqual(preview.session, working)
  }

  /// A session whose host's link is down is never read, and says so; a host that can't read it
  /// says so too.
  func testAStaleOrUnreadableScreenIsUnavailable() async {
    let capture = SpyCapture()
    let preview = AgentsPanelPreview(capturer: capture)
    preview.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
    preview.follow(F.session(id: working, working: true, stale: true))
    XCTAssertEqual(preview.screen, .unavailable)
    XCTAssertTrue(capture.asked.isEmpty)

    preview.follow(sessions()[2])
    await until { preview.screen != .loading }
    XCTAssertEqual(preview.screen, .unavailable, "no reply")
    preview.stop()
  }

  /// Value: protects=the session followed going stale stops its reads and gives up its screen,
  /// and coming back reads it afresh from loading, so a capture from before the link dropped is
  /// never shown as current (#922 story 52); fails_when=a stale session's reads go on, or the old
  /// capture shows unlabelled after the reconnect; seam=AgentsPanelPreview.follow
  func testTheFollowedSessionGoingStaleStopsItsReads() async {
    let capture = SpyCapture()
    capture.replies[working] = "before"
    let steps = Steps()
    let preview = AgentsPanelPreview(capturer: capture)
    preview.sleep = { _ in try await steps.sleep() }
    preview.follow(F.session(id: working, working: true))
    await until { steps.waiting == 1 }
    XCTAssertEqual(preview.screen, .text("before"))

    preview.follow(F.session(id: working, working: true, stale: true))
    XCTAssertEqual(preview.screen, .unavailable, "the link dropped")
    steps.step()
    try? await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(capture.asked.count, 1, "a stale session isn't read")

    capture.holds = true
    preview.follow(F.session(id: working, working: true))
    XCTAssertEqual(preview.screen, .loading, "back: read afresh")
    await until { capture.pending.count == 1 }
    capture.replies[working] = "after"
    capture.release()
    await until { preview.screen != .loading }
    XCTAssertEqual(preview.screen, .text("after"))
    preview.stop()
    steps.drain()
  }

  /// One failed read (a busy daemon, a slow link) keeps the screen already shown; only a few in a
  /// row give way to "can't be shown".
  func testAMissedReadKeepsTheScreenShown() {
    let shown = AgentsPanelPreview.Screen.text("$ npm test")
    XCTAssertEqual(AgentsPanelPreview.shown(nil, after: shown, misses: 1), shown)
    XCTAssertEqual(
      AgentsPanelPreview.shown(nil, after: shown, misses: AgentsPanelPreview.missesKept),
      .unavailable)
    XCTAssertEqual(AgentsPanelPreview.shown(nil, after: .loading, misses: 1), .unavailable)
    XCTAssertEqual(AgentsPanelPreview.shown("next", after: shown, misses: 0), .text("next"))
  }

  /// Value: protects=the panel stays key while it fades out, and a key pressed then neither answers
  /// a request nor opens a terminal; fails_when=a digit after Escape answers; seam=AgentsPanelModel
  func testKeysDoNothingOnceThePanelHasClosed() {
    let answers = SpyAnswering()
    let model = openedModel(answers: answers)
    model.closed()
    XCTAssertEqual(model.handle(.digit(1)), .handled)
    XCTAssertEqual(model.handle(.return), .handled)
    model.send(
      AgentAnswer(heldID: "h", decision: .allow, label: "Allow", isPrimary: true, detail: nil),
      to: permission)
    XCTAssertTrue(answers.sent.isEmpty)
  }

  func testAScreenKeepsItsLastLines() {
    let text = (1...100).map { "line \($0)" }.joined(separator: "\n")
    let kept = AgentsPanelPreview.trimmed(text).split(separator: "\n")
    XCTAssertEqual(kept.count, AgentsPanelPreview.shownLines)
    XCTAssertEqual(kept.last, "line 100")
  }
}

// MARK: - Spies

@MainActor
final class SpyCapture: AgentScreenCapturing {
  var asked: [UUID] = []
  var replies: [UUID: String] = [:]
  /// Reads wait for `release()`.
  var holds = false
  private(set) var pending: [CheckedContinuation<Void, Never>] = []

  func capture(_ session: AgentSession) async -> String? {
    asked.append(session.id)
    if holds { await withCheckedContinuation { pending.append($0) } }
    return replies[session.id]
  }

  /// Answers every held read, newest first: the old one lands last.
  func release() {
    let held = pending
    holds = false
    for continuation in held.reversed() { continuation.resume() }
  }
}

@MainActor
final class SpyAnswering: AgentAnswering {
  var sent: [AgentAnswer] = []
  func answer(_ answer: AgentAnswer, for session: AgentSession) { sent.append(answer) }
}

/// A sleep the test steps by hand.
final class Steps: @unchecked Sendable {
  private let lock = NSLock()
  private var waiters: [CheckedContinuation<Void, Error>] = []

  var waiting: Int { lock.withLock { waiters.count } }

  func sleep() async throws {
    try await withCheckedThrowingContinuation { continuation in
      lock.withLock { waiters.append(continuation) }
    }
  }

  func step() {
    let next = lock.withLock { waiters.isEmpty ? nil : waiters.removeFirst() }
    next?.resume()
  }

  /// Ends every sleep still waiting, so no continuation is left behind.
  func drain() {
    let all = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
      defer { waiters = [] }
      return waiters
    }
    for continuation in all { continuation.resume(throwing: CancellationError()) }
  }
}
