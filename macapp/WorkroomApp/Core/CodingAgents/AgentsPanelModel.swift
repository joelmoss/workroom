import Foundation
import Observation

/// What the Agents panel shows and does (#764), apart from its window: the list of coding agents
/// grouped by status, the selected one (the first shown, until the user picks another), the live
/// preview of its screen, and its keys. `AgentsPanelController` calls `opened()` as the panel comes
/// up and `closed()` as it goes; the list, its tabs follower, the ticker and the preview's reads run
/// only between the two.
///
/// Keys: ↑↓ choose, ↩ goes to the chosen terminal, 1–3 answer it, Escape closes (once the
/// request's popover, if it is up, has gone), and any other
/// character types into the filter, which keeps the keyboard focus throughout. A digit answers
/// only while the user is choosing, not typing: once they type into the filter, digits type there
/// too (a filter for "v2" must never answer), until ↑ or ↓ chooses again.
@MainActor
@Observable
final class AgentsPanelModel {
  /// What a key did, for the controller.
  enum KeyOutcome: Equatable {
    /// The panel's: done.
    case handled
    /// Not the panel's: the filter field's own editing has it.
    case pass
    /// Close the panel, the user returning to where they were.
    case close
    /// Go to this session's terminal.
    case open(UUID)
  }

  let list: AgentsList
  let preview: AgentsPanelPreview
  /// The chosen row. Repaired as rows come and go: it stays on its row while that is shown, and
  /// goes to the first shown otherwise.
  private(set) var selected: UUID? {
    didSet { if selected != oldValue { showsRequestDetail = false } }
  }
  /// The user typed into the filter since they last chose with ↑↓: digits type, not answer.
  private(set) var isTyping = false
  /// Rises each time the panel opens: the view focuses its filter field on it.
  private(set) var openings = 0
  private(set) var isOpen = false
  /// The chosen row's whole request is up in its popover (the preview's detail button). Escape
  /// takes it down first, and only the next Escape closes the panel. It goes when the choice moves
  /// or the panel closes.
  var showsRequestDetail = false

  /// A session by id. A seam for tests.
  @ObservationIgnored var session: (UUID) -> AgentSession? = { AgentsDirectory.shared.session($0) }
  /// Who answers a waiting row. A seam for tests.
  @ObservationIgnored var answerer: () -> any AgentAnswering = { AgentAnswerers.shared }
  @ObservationIgnored var ticker: AgentsTicker = .shared
  @ObservationIgnored private var follower: AgentsTabsFollower?
  @ObservationIgnored private var generation = 0
  /// Whether `opened()` starts a tabs follower: off in tests, which have no windows.
  @ObservationIgnored var followsTabs = true

  init(list: AgentsList = AgentsList(), preview: AgentsPanelPreview = AgentsPanelPreview()) {
    self.list = list
    self.preview = preview
  }

  /// The rows shown, in order: the panel folds no group.
  var shownRows: [AgentRow] { AgentsKeyboard.shownRows(list.sections) }

  var selectedRow: AgentRow? { selected.flatMap { id in shownRows.first { $0.id == id } } }

  /// The filter, as the field edits it. Typing into it means digits type too.
  var filter: String {
    get { list.filter }
    set {
      guard newValue != list.filter else { return }
      list.filter = newValue
      isTyping = true
      repair()
    }
  }

  // MARK: Opening and closing

  /// The panel came up: an empty filter, every group open, the first row chosen, and its screen
  /// read from now.
  func opened() {
    guard !isOpen else { return }
    isOpen = true
    openings += 1
    isTyping = false
    list.filter = ""
    list.restoreCollapsed([])
    list.start()
    if followsTabs {
      let follower = AgentsTabsFollower(list: list)
      follower.start()
      self.follower = follower
    }
    ticker.begin()
    selected = nil
    generation += 1
    follow(generation)
  }

  /// The panel went: nothing more is read or ticked for it.
  func closed() {
    guard isOpen else { return }
    isOpen = false
    showsRequestDetail = false
    list.isPointerInside = false
    list.stop()
    follower?.stop()
    follower = nil
    ticker.end()
    preview.stop()
  }

  /// Keeps the selection and the preview with the rows while the panel is open. `generation` is
  /// the opening it follows for: a change heard after the panel closed and opened again belongs to
  /// the last opening's follow, which ends there, so only one ever runs.
  private func follow(_ generation: Int) {
    guard isOpen, generation == self.generation else { return }
    _ = withObservationTracking {
      list.sections
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.follow(generation) }
    }
    repair()
  }

  /// The selection on a row that is shown, and the preview on its session.
  func repair() {
    let rows = shownRows
    let kept = AgentsKeyboard.repaired(selected, in: rows) ?? rows.first?.id
    if kept != selected { selected = kept }
    guard isOpen else { return }
    preview.follow(kept.flatMap(session))
  }

  // MARK: Choosing

  /// Chooses `id` (a click on its row).
  func select(_ id: UUID) {
    guard isOpen, shownRows.contains(where: { $0.id == id }) else { return }
    selected = id
    isTyping = false
    repair()
  }

  /// Answers the chosen row's request with `answer` (its button). Never once the panel has closed:
  /// it stays key for its fade, and a key pressed then must not answer a request.
  func send(_ answer: AgentAnswer, to id: UUID) {
    guard isOpen, let session = session(id) else { return }
    answerer().answer(answer, for: session)
  }

  /// What `key` does. Nothing once the panel has closed, while it fades.
  func handle(_ key: AgentsKeyboard.Key) -> KeyOutcome {
    guard isOpen else { return .handled }
    switch key {
    case .escape where showsRequestDetail:
      showsRequestDetail = false
      return .handled
    case .escape:
      return .close
    case .return:
      guard let selected = selectedRow?.id else { return .handled }
      return .open(selected)
    case .digit where isTyping, .text, .tab:
      return .pass
    case .up, .down, .digit:
      break
    }
    let action = AgentsKeyboard.action(
      for: key, rows: shownRows, selected: selected, filter: filter, inFilter: false)
    switch action {
    case .select(let id?), .focusList(let id?):
      selected = id
      isTyping = false
      repair()
      return .handled
    case .answer(let answer, let row):
      send(answer, to: row)
      return .handled
    case .open(let id):
      return .open(id)
    case .nothing, .select(nil), .focusList(nil), .clearFilter:
      return .handled
    case .type, .reply, .pass:
      return .pass
    }
  }
}
