import DaemonConnection
import WorkroomDomain
import XCTest

@testable import Workroom

/// The Agents view's agent card (#924): when it opens, swaps, grows into the peek and closes, with
/// time stepped by hand through the presenter's sleep and the screen's reads counted.
@MainActor
final class AgentCardPresenterTests: XCTestCase {
  typealias F = AgentFixtures
  typealias P = AgentCardPresenter

  private let waiting = UUID()
  private let working = UUID()
  private let finished = UUID()

  private var clock = CardClock()
  private var capture = SpyCapture()
  private var known: [UUID: AgentSession] = [:]

  override func tearDown() {
    clock.drain()
    super.tearDown()
  }

  // MARK: Fixtures

  private func sessions(waitingWorks: Bool = false) -> [AgentSession] {
    [
      waitingWorks
        ? F.session(id: waiting, working: true)
        : F.session(
          id: waiting, blocked: [F.record(.blocked, kind: .permission)],
          held: ProgramStatusHeld(id: "h", tool: "Bash", summary: "npm test")),
      F.session(id: working, working: true),
      F.session(id: finished, done: F.record(.done, message: "3 files changed")),
    ]
  }

  /// A presenter over `sessions()`, its time on `clock` and its screen reads on `capture`.
  private func presenter() -> P {
    let preview = AgentsPanelPreview(capturer: capture)
    preview.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
    let presenter = P(preview: preview)
    let clock = clock
    presenter.sleep = { try await clock.sleep($0) }
    known = Dictionary(uniqueKeysWithValues: sessions().map { ($0.id, $0) })
    presenter.session = { [unowned self] in known[$0] }
    presenter.rowsChanged(sessions().map { F.row($0) })
    return presenter
  }

  /// A presenter with `id`'s card open, the clock idle.
  private func opened(_ id: UUID) async -> P {
    let presenter = presenter()
    presenter.selectedByKeyboard(id)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == id }
    return presenter
  }

  private func until(_ condition: () -> Bool) async {
    for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
  }

  /// Lets any task the presenter started run, so a test can see that nothing changed.
  private func settle() async { try? await Task.sleep(for: .milliseconds(30)) }

  // MARK: Opening

  /// Value: protects=the card opens about 120 ms after the pointer rests on a row, not at once,
  /// and the preview starts reading that row's screen as it opens; fails_when=the card opens with
  /// no delay, with another, or never; seam=AgentCardPresenter.pointerEnteredRow + sleep
  func testTheCardOpensAfterTheShowDelay() async {
    let presenter = presenter()
    presenter.pointerEnteredRow(working)
    XCTAssertNil(presenter.openRow, "not at once")
    await until { clock.waiting == 1 }
    XCTAssertEqual(clock.asked, [.milliseconds(120)])
    XCTAssertTrue(capture.asked.isEmpty, "no screen read before the card opens")

    clock.advance()
    await until { presenter.openRow == working }
    XCTAssertEqual(presenter.openRow, working)
    XCTAssertFalse(presenter.isPeek)
    await until { capture.asked == [working] }
    XCTAssertEqual(capture.asked, [working])
    XCTAssertEqual(presenter.preview.session, working)
  }

  /// Value: protects=moving off a row before the delay ends opens nothing, and ↑↓ open the chosen
  /// row's card after the same delay; fails_when=a row the pointer only crossed opens its card,
  /// or the keyboard opens one at once; seam=AgentCardPresenter.pointerLeftRow/selectedByKeyboard
  func testCrossingARowOpensNothingAndTheKeyboardWaitsTheSameDelay() async {
    let presenter = presenter()
    presenter.pointerEnteredRow(working)
    await until { clock.waiting == 1 }
    presenter.pointerLeftRow(working)
    await until { clock.waiting == 0 }
    clock.advance()
    await settle()
    XCTAssertNil(presenter.openRow, "crossed, never rested on")

    presenter.selectedByKeyboard(finished)
    XCTAssertNil(presenter.openRow)
    await until { clock.waiting == 1 }
    XCTAssertEqual(clock.asked.last, .milliseconds(120))
    clock.advance()
    await until { presenter.openRow == finished }
    XCTAssertEqual(presenter.openRow, finished)
  }

  /// Value: protects=with a card open, the next row's card opens at once, whether the pointer's
  /// leave or the next row's enter arrives first, and its screen is read; fails_when=a swap waits
  /// the show delay again or closes the card between rows; seam=AgentCardPresenter pointer events
  func testAnOpenCardSwapsToTheNextRowWithNoNewDelay() async {
    let presenter = presenter()
    presenter.pointerEnteredRow(waiting)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == waiting }

    presenter.pointerLeftRow(waiting)
    presenter.pointerEnteredRow(working)
    XCTAssertEqual(presenter.openRow, working, "swapped at once")
    await until { capture.asked.count == 2 }

    presenter.pointerEnteredRow(finished)
    presenter.pointerLeftRow(working)
    XCTAssertEqual(presenter.openRow, finished, "an enter before the last leave swaps too")
    await settle()
    XCTAssertEqual(presenter.openRow, finished)
    XCTAssertEqual(
      clock.asked, [.milliseconds(120), .milliseconds(250)], "only the first open waited")
    await until { capture.asked.count == 3 }
    XCTAssertEqual(capture.asked, [waiting, working, finished])
  }

  /// Value: protects=leaving the row keeps the card for about 250 ms, the pointer moving into the
  /// card keeps it open, and leaving both closes it and stops the screen's reads;
  /// fails_when=the card closes at once, closes under the pointer, or stays once it's gone;
  /// seam=AgentCardPresenter.pointerEnteredCard/pointerLeftCard + sleep
  func testTheLeaveGraceLetsThePointerIntoTheCard() async {
    let presenter = presenter()
    presenter.pointerEnteredRow(working)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == working }

    presenter.pointerLeftRow(working)
    XCTAssertEqual(presenter.openRow, working, "not closed at once")
    await until { clock.waiting == 1 }
    XCTAssertEqual(clock.asked.last, .milliseconds(250))
    presenter.pointerEnteredCard()
    await until { clock.waiting == 0 }
    clock.advance()
    await settle()
    XCTAssertEqual(presenter.openRow, working, "open while the pointer is over it")

    presenter.pointerLeftCard()
    await until { clock.waiting == 1 }
    XCTAssertEqual(presenter.openRow, working)
    clock.advance()
    await until { presenter.openRow == nil }
    XCTAssertNil(presenter.openRow, "closed once the pointer left both")
    XCTAssertNil(presenter.preview.session, "the screen's reads stop")
  }

  /// Value: protects=↑↓ choosing a row while the pointer rests on another isn't undone by the
  /// pointer then leaving its row; fails_when=the pointer's leave cancels the keyboard's card;
  /// seam=AgentCardPresenter.selectedByKeyboard + pointerLeftRow
  func testTheKeyboardsChoiceOutlastsThePointerLeavingAnotherRow() async {
    let presenter = presenter()
    presenter.pointerEnteredRow(waiting)
    presenter.selectedByKeyboard(finished)
    presenter.pointerLeftRow(waiting)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == finished }
    XCTAssertEqual(presenter.openRow, finished)
    await settle()
    XCTAssertEqual(clock.waiting, 0, "no leave grace for a card the keyboard chose")
  }

  // MARK: Closing

  /// Value: protects=a card closed under the pointer (a click on its body goes to the terminal)
  /// doesn't leave the next card unable to close; fails_when=the pointer is still counted over a
  /// card that has gone, so the next card never starts its grace; seam=AgentCardPresenter.clicked
  func testACardClosedUnderThePointerLetsTheNextOneClose() async {
    let presenter = presenter()
    presenter.pointerEnteredRow(working)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == working }
    presenter.pointerLeftRow(working)
    presenter.pointerEnteredCard()
    presenter.clicked()
    XCTAssertNil(presenter.openRow)

    presenter.pointerEnteredRow(finished)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == finished }
    presenter.pointerLeftRow(finished)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == nil }
    XCTAssertNil(presenter.openRow)
  }

  /// Value: protects=a row that goes while its card waits to open never opens one;
  /// fails_when=a card opens for a row the list no longer has; seam=AgentCardPresenter.rowsChanged
  func testARowThatGoesDuringTheDelayOpensNothing() async {
    let presenter = presenter()
    presenter.pointerEnteredRow(working)
    await until { clock.waiting == 1 }
    presenter.rowsChanged(sessions().filter { $0.id != working }.map { F.row($0) })
    clock.advance()
    await settle()
    XCTAssertNil(presenter.openRow)
    XCTAssertTrue(capture.asked.isEmpty)
  }

  /// Value: protects=Esc, a scroll and a click each close the card and stop its reads, and Esc
  /// passes on with no card; a click while a card is about to open stops it opening;
  /// fails_when=any of them leaves the card up, or Esc is swallowed with nothing to close;
  /// seam=AgentCardPresenter.escape/scrolled/clicked
  func testEscapeScrollingAndAClickCloseTheCard() async {
    let presenter = presenter()
    XCTAssertFalse(presenter.escape(), "nothing to close: the key goes on")

    for close in [
      { XCTAssertTrue(presenter.escape()) }, { presenter.scrolled() }, { presenter.clicked() },
    ] {
      presenter.pointerEnteredRow(working)
      await until { clock.waiting == 1 }
      clock.advance()
      await until { presenter.openRow == working }
      close()
      XCTAssertNil(presenter.openRow)
      XCTAssertNil(presenter.preview.session)
    }

    presenter.pointerEnteredRow(finished)
    await until { clock.waiting == 1 }
    presenter.clicked()
    await until { clock.waiting == 0 }
    clock.advance()
    await settle()
    XCTAssertNil(presenter.openRow, "a click during the delay stops the card opening")
  }

  /// Value: protects=the card closes when its row goes (its session ended and was cleared), and
  /// its screen is read no more; fails_when=the card describes a row that no longer exists;
  /// seam=AgentCardPresenter.rowsChanged
  func testTheCardClosesWhenItsRowGoes() async {
    let presenter = await opened(working)
    presenter.rowsChanged(sessions().filter { $0.id != working }.map { F.row($0) })
    XCTAssertNil(presenter.openRow)
    XCTAssertNil(presenter.preview.session)
  }

  /// Value: protects=a row moving section (Needs you to Working after Allow) keeps its card open on
  /// the same row, its screen still read without a restart; fails_when=the card closes, swaps, or
  /// re-reads on a section change; seam=AgentCardPresenter.rowsChanged
  func testTheCardFollowsItsRowIntoAnotherSection() async {
    let presenter = await opened(waiting)
    await until { capture.asked.count == 1 }
    let moved = sessions(waitingWorks: true)
    XCTAssertNotEqual(F.row(moved[0]).group, F.row(sessions()[0]).group, "it changed section")
    known = Dictionary(uniqueKeysWithValues: moved.map { ($0.id, $0) })
    presenter.rowsChanged(moved.map { F.row($0) })
    XCTAssertEqual(presenter.openRow, waiting)
    XCTAssertEqual(presenter.preview.session, waiting)
    await settle()
    XCTAssertEqual(capture.asked, [waiting], "the same session's reads go on")
  }

  /// Value: protects=a card whose row is no longer shown (it moved into a folded section, such as
  /// Ended, which starts folded, or its section was folded) closes rather than float beside
  /// unrelated rows, while a row moving to another shown section keeps it (story 48);
  /// fails_when=the card outlives its row's showing, or closes on a move between shown sections;
  /// seam=AgentCardPresenter.sectionsChanged
  func testTheCardClosesWhenItsRowIsNoLongerShown() async {
    let presenter = await opened(working)
    let rows = sessions().map { F.row($0) }
    func section(_ id: String, _ rows: [AgentRow], folded: Bool = false) -> AgentsList.Section {
      AgentsList.Section(id: id, title: id, status: nil, rows: rows, isCollapsed: folded)
    }
    presenter.sectionsChanged([
      section("status.needsYou", [rows[0], rows[1]]), section("status.finished", [rows[2]]),
    ])
    XCTAssertEqual(presenter.openRow, working, "moved to another shown section: kept")

    presenter.sectionsChanged([
      section("status.needsYou", [rows[0]]), section("status.ended", [rows[1]], folded: true),
      section("status.finished", [rows[2]]),
    ])
    XCTAssertNil(presenter.openRow, "its section is folded")
    XCTAssertNil(presenter.preview.session)
  }

  // MARK: The peek

  /// Value: protects=holding ⌥ grows the open card into the peek and letting go shrinks it; held
  /// across rows each card opens as a peek; pressed away from any row it does nothing;
  /// fails_when=⌥ doesn't peek, sticks after release, or is taken away from the rows;
  /// seam=AgentCardPresenter.optionChanged
  func testHoldingOptionPeeksAndCarriesAcrossRows() async {
    let presenter = presenter()
    XCTAssertFalse(presenter.optionChanged(held: true), "away from any row ⌥ isn't taken")
    presenter.optionChanged(held: false)

    presenter.pointerEnteredRow(waiting)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == waiting }
    XCTAssertFalse(presenter.isPeek)
    XCTAssertTrue(presenter.optionChanged(held: true))
    XCTAssertTrue(presenter.isPeek)
    presenter.optionChanged(held: false)
    XCTAssertFalse(presenter.isPeek, "shrinks on release")

    presenter.optionChanged(held: true)
    presenter.pointerLeftRow(waiting)
    presenter.pointerEnteredRow(working)
    XCTAssertEqual(presenter.openRow, working)
    XCTAssertTrue(presenter.isPeek, "⌥ held across rows opens each as a peek")
    presenter.optionChanged(held: false)
    XCTAssertFalse(presenter.isPeek)
  }

  /// Value: protects=Space switches the peek on and off while the list has focus and the card is
  /// open, and otherwise goes on to the terminal; the switch ends when the card closes;
  /// fails_when=Space peeks from a terminal's focus, doesn't stay on, or survives a close;
  /// seam=AgentCardPresenter.space
  func testSpaceSwitchesThePeekOnlyWhenTheListHasFocus() async {
    let presenter = await opened(working)
    XCTAssertFalse(presenter.space(listHasFocus: false), "a terminal gets its space")
    XCTAssertFalse(presenter.isPeek)

    XCTAssertTrue(presenter.space(listHasFocus: true))
    XCTAssertTrue(presenter.isPeek)
    presenter.optionChanged(held: true)
    presenter.optionChanged(held: false)
    XCTAssertTrue(presenter.isPeek, "switched on stays on past ⌥")
    XCTAssertTrue(presenter.space(listHasFocus: true))
    XCTAssertFalse(presenter.isPeek, "switched off")

    XCTAssertTrue(presenter.space(listHasFocus: true))
    XCTAssertTrue(presenter.escape())
    XCTAssertFalse(presenter.isPeek)
    XCTAssertFalse(presenter.space(listHasFocus: true), "no card: Space goes on")

    presenter.selectedByKeyboard(finished)
    await until { clock.waiting == 1 }
    clock.advance()
    await until { presenter.openRow == finished }
    XCTAssertFalse(presenter.isPeek, "a closed card's peek doesn't come back")
  }

  func testThePeekBarSwitchesThePeekWhereverFocusIs() async {
    let presenter = await opened(working)
    presenter.togglePeek()
    XCTAssertTrue(presenter.isPeek)
    presenter.togglePeek()
    XCTAssertFalse(presenter.isPeek)

    presenter.togglePeek()
    presenter.optionChanged(held: true)
    presenter.togglePeek()
    XCTAssertTrue(presenter.isPeek, "still a peek while ⌥ is held")
    presenter.optionChanged(held: false)
    XCTAssertFalse(presenter.isPeek, "switched off, it shrinks once ⌥ is let go")

    presenter.clicked()
    presenter.togglePeek()
    XCTAssertFalse(presenter.isPeek, "no card, no peek")
  }
}

// MARK: - A clock stepped by hand

/// The presenter's sleep: each call waits until the test advances, and records what it asked for.
/// A cancelled sleep stops waiting at once, as `Task.sleep` does.
final class CardClock: @unchecked Sendable {
  private let lock = NSLock()
  private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var durations: [Duration] = []

  /// Sleeps waiting now.
  var waiting: Int { lock.withLock { waiters.count } }
  /// Every duration asked for, in order.
  var asked: [Duration] { lock.withLock { durations } }

  func sleep(_ duration: Duration) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let cancelled = lock.withLock { () -> Bool in
          durations.append(duration)
          if Task.isCancelled { return true }
          waiters[id] = continuation
          return false
        }
        if cancelled { continuation.resume(throwing: CancellationError()) }
      }
    } onCancel: {
      let waiter = lock.withLock { waiters.removeValue(forKey: id) }
      waiter?.resume(throwing: CancellationError())
    }
  }

  /// Ends every sleep waiting now: the time each asked for has passed.
  func advance() {
    for continuation in take() { continuation.resume() }
  }

  /// Ends every sleep still waiting with an error, so no continuation is left behind.
  func drain() {
    for continuation in take() { continuation.resume(throwing: CancellationError()) }
  }

  private func take() -> [CheckedContinuation<Void, Error>] {
    lock.withLock {
      defer { waiters = [:] }
      return Array(waiters.values)
    }
  }
}
