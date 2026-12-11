import Foundation
import Observation

/// When the Agents view's agent card opens, swaps, grows into the peek and closes (#922, #924).
/// One per Agents view. It holds no view: the view reports what the user does through the event
/// methods below and draws `openRow`'s card, as a peek while `isPeek`.
///
/// - The pointer resting on a row, or the keyboard choosing one, opens its card after `showDelay`.
///   Once a card is open, or while its leave grace runs, another row's card opens at once (a warm
///   swap), so reading down the list costs no new delay.
/// - The pointer leaving the row starts `leaveGrace`, so it can cross into the card; the card
///   closes once the grace ends with the pointer over neither a row nor the card. A card the
///   keyboard opened stays until the keyboard, Esc, a scroll or a click closes it.
/// - Esc, a scroll, a click on the row or the card's body, and its row going from the list or into
///   a folded section close it. The card's own buttons (Allow, Open PR, the peek bar) are not a click here: after an
///   answer the card stays open and follows its row into its new section.
/// - ⌥ held makes the open card a peek until it is let go, and keeps doing so across rows. Space,
///   only while the list has keyboard focus, switches the peek on and off until the card closes.
/// - While a card is open, `preview` follows its session's screen; it stops when the card closes.
///
/// Time comes from `sleep`, as in `AgentsPanelPreview`, so tests step it.
@MainActor
@Observable
final class AgentCardPresenter {
  /// The row whose card is open (an `AgentRow.id`, the session's id); nil with none.
  private(set) var openRow: UUID?
  /// The open card is grown into the peek: ⌥ is held, or Space switched it on.
  var isPeek: Bool { openRow != nil && (optionHeld || peekSwitchedOn) }

  /// Reads the open card's session's screen: its last lines in the card, a screen-height of them in
  /// the peek, and the row's Read Screen action.
  let preview: AgentsPanelPreview

  /// A session by id: what the preview reads for the open row. Nil for a row with no live session
  /// (an ended conversation the app keeps), whose card shows no screen. A seam for tests.
  @ObservationIgnored var session: (UUID) -> AgentSession? = { AgentsDirectory.shared.session($0) }
  /// Waits a duration: the show delay and the leave grace. A seam so tests step it.
  @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = {
    try await Task.sleep(for: $0)
  }

  /// How long the pointer rests on a row, or the keyboard stays on it, before its card opens.
  nonisolated static let showDelay = Duration.milliseconds(120)
  /// How long the card stays after the pointer leaves the row and the card, so it can cross the gap.
  nonisolated static let leaveGrace = Duration.milliseconds(250)

  /// Where the open card came from: a keyboard-chosen card ignores the pointer leaving rows.
  private enum Source { case pointer, keyboard }

  @ObservationIgnored private var source = Source.pointer
  /// The row under the pointer; nil over none.
  @ObservationIgnored private var hoveredRow: UUID?
  @ObservationIgnored private var pointerInCard = false
  private var optionHeld = false
  private var peekSwitchedOn = false
  /// The ids of the rows the list shows now.
  @ObservationIgnored private var rows: Set<UUID> = []
  /// The show delay or the leave grace now running; one at a time.
  @ObservationIgnored private var timer: Task<Void, Never>?
  /// The leave grace is running: the card is still warm, so a new row swaps at once.
  @ObservationIgnored private var inGrace = false

  init(preview: AgentsPanelPreview = AgentsPanelPreview()) {
    self.preview = preview
  }

  // MARK: Events from the Agents view

  /// The pointer came onto row `id`.
  func pointerEnteredRow(_ id: UUID) {
    hoveredRow = id
    show(id, from: .pointer)
  }

  /// The pointer left row `id`. A leave for a row it has already moved on from is ignored: the
  /// next row's enter can arrive first.
  func pointerLeftRow(_ id: UUID) {
    guard hoveredRow == id else { return }
    hoveredRow = nil
    pointerLeft()
  }

  /// The pointer came onto the open card: it stays open while the pointer is over it.
  func pointerEnteredCard() {
    pointerInCard = true
    if inGrace { cancelTimer() }
  }

  /// The pointer left the card.
  func pointerLeftCard() {
    pointerInCard = false
    pointerLeft()
  }

  /// ↑ or ↓ chose row `id` in the list; nil chose none, which closes the card.
  func selectedByKeyboard(_ id: UUID?) {
    guard let id else { return close() }
    show(id, from: .keyboard)
  }

  /// ⌥ went down (`held`) or up. Returns whether the presenter took it: only while a card is open
  /// or the pointer is over a row, else ⌥ keeps its ordinary meaning. Letting go is always taken,
  /// so the view can resync from the modifier flags after a missed key-up.
  @discardableResult
  func optionChanged(held: Bool) -> Bool {
    guard held else {
      let was = optionHeld
      optionHeld = false
      return was
    }
    guard openRow != nil || hoveredRow != nil else { return false }
    optionHeld = true
    return true
  }

  /// Space was pressed. While the Agents view's list has keyboard focus and a card is open, it
  /// switches the peek on or off and returns true; otherwise returns false, and the key goes on
  /// to whatever has focus (a terminal types the space).
  func space(listHasFocus: Bool) -> Bool {
    guard listHasFocus, openRow != nil else { return false }
    peekSwitchedOn.toggle()
    return true
  }

  /// The card's "More of the screen" bar was clicked: the peek switches as Space switches it,
  /// wherever the keyboard is. While ⌥ is held the card stays a peek whatever the bar says.
  func togglePeek() {
    guard openRow != nil else { return }
    peekSwitchedOn = !isPeek
  }

  /// Esc was pressed. Closes the card, or one about to open; returns false with neither, so the
  /// key goes on.
  func escape() -> Bool {
    guard openRow != nil || timer != nil else { return false }
    close()
    return true
  }

  /// The Agents view scrolled: the card would point at a row that has moved.
  func scrolled() { close() }

  /// A click on a row, or on the card's body or screen, which go to the terminal. Not the card's
  /// buttons, which do only their own thing.
  func clicked() { close() }

  /// The rows the list shows now. The open card follows its row by id, so a row that moved to
  /// another shown section keeps its card; a row no longer shown (its session ended and was
  /// cleared, or its section is folded) closes it.
  func rowsChanged(_ rows: [AgentRow]) {
    self.rows = Set(rows.map(\.id))
    if let hoveredRow, !self.rows.contains(hoveredRow) { self.hoveredRow = nil }
    guard let open = openRow else { return }
    guard self.rows.contains(open) else { return close() }
    preview.follow(session(open))
  }

  /// The list's sections now: their rows as `rowsChanged` takes them, only those shown. A row
  /// that moved into a folded section (Ended starts folded), or whose section was folded, closes
  /// its card, which would otherwise float beside rows it doesn't describe.
  func sectionsChanged(_ sections: [AgentsList.Section]) {
    rowsChanged(AgentsKeyboard.shownRows(sections))
  }

  /// The Agents view went away: close the card and stop every timer and read.
  func stop() {
    optionHeld = false
    hoveredRow = nil
    close()
  }

  // MARK: Opening and closing

  private func show(_ id: UUID, from source: Source) {
    guard rows.contains(id) else { return }
    if openRow != nil {
      cancelTimer()
      open(id, from: source)
      return
    }
    cancelTimer()
    self.source = source
    timer = Task { [weak self] in
      do { try await self?.sleep(Self.showDelay) } catch { return }
      guard !Task.isCancelled, let self else { return }
      self.timer = nil
      // The row may have gone from the list while its card waited.
      guard self.rows.contains(id) else { return }
      self.open(id, from: source)
    }
  }

  private func open(_ id: UUID, from source: Source) {
    self.source = source
    if openRow != id { openRow = id }
    preview.follow(session(id))
  }

  /// The pointer left a row or the card: with it over neither, a pointer-opened card starts its
  /// grace, and one still waiting to open won't.
  private func pointerLeft() {
    guard hoveredRow == nil, !pointerInCard, source == .pointer else { return }
    guard openRow != nil else { return cancelTimer() }
    cancelTimer()
    inGrace = true
    timer = Task { [weak self] in
      do { try await self?.sleep(Self.leaveGrace) } catch { return }
      guard !Task.isCancelled, let self else { return }
      self.timer = nil
      self.inGrace = false
      self.close()
    }
  }

  private func close() {
    cancelTimer()
    peekSwitchedOn = false
    source = .pointer
    // A card ordered out under the pointer may never report the pointer leaving it.
    pointerInCard = false
    guard openRow != nil else { return }
    openRow = nil
    preview.stop()
  }

  private func cancelTimer() {
    timer?.cancel()
    timer = nil
    inGrace = false
  }
}
