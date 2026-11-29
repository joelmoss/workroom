import Foundation

/// The Agents tab's keys (#761), as one pure rule over what is on screen: ↑ and ↓ move the
/// selection through the rows shown (a collapsed group's are not), ↩ opens the selected row's
/// terminal, 1–3 answer it, Tab opens its reply field, and any other character types into the
/// filter. In the filter, ↓ goes back to the list, ↩ opens the first match and Escape clears it.
/// Selection is by id, so it holds through a re-sort and goes only when its row does.
enum AgentsKeyboard {
  /// A key, as the tab hears it.
  enum Key: Equatable {
    case up, down, `return`, escape
    /// Tab, with no modifier: the one key typing never claims.
    case tab
    /// A digit, 0–9.
    case digit(Int)
    /// Any other printable text, with no ⌘, ⌃ or ⌥ held.
    case text(String)
  }

  /// What the key does.
  enum Action: Equatable {
    /// Selects the row (nil: none), focus staying on the list.
    case select(UUID?)
    case open(UUID)
    case answer(AgentAnswer, row: UUID)
    /// The row's reply field opens, with the keys.
    case reply(UUID)
    /// Focus goes to the filter, with `text` typed at its end.
    case type(String)
    /// Focus goes from the filter to the list, selecting the row.
    case focusList(select: UUID?)
    /// The filter empties; focus stays in it.
    case clearFilter
    /// The key is the tab's, and does nothing now.
    case nothing
    /// The key is not the tab's: whoever is next has it (the filter field's own editing).
    case pass
  }

  /// What `key` does with `rows` shown in this order, `selected` selected and the filter `filter`,
  /// with focus in the filter or on the list. While a row's reply field has the keys (`replying`)
  /// none of them is the tab's: a digit typed in a reply must never answer a request.
  static func action(
    for key: Key, rows: [AgentRow], selected: UUID?, filter: String, inFilter: Bool,
    replying: Bool = false
  ) -> Action {
    if replying { return .pass }
    let ids = rows.map(\.id)
    let current = selected.flatMap { ids.contains($0) ? $0 : nil }
    if inFilter {
      switch key {
      case .down: return .focusList(select: current ?? ids.first)
      case .return: return ids.first.map { .open(current ?? $0) } ?? .pass
      case .escape: return filter.isEmpty ? .focusList(select: current) : .clearFilter
      case .up, .digit, .text, .tab: return .pass
      }
    }
    switch key {
    case .down:
      guard let current, let index = ids.firstIndex(of: current) else {
        return ids.first.map { .select($0) } ?? .pass
      }
      return .select(ids[min(index + 1, ids.count - 1)])
    case .up:
      guard let current, let index = ids.firstIndex(of: current) else {
        return ids.last.map { .select($0) } ?? .pass
      }
      return .select(ids[max(index - 1, 0)])
    case .return:
      return current.map { .open($0) } ?? .pass
    case .escape:
      return current == nil ? .pass : .select(nil)
    case .tab:
      guard let current, let row = rows.first(where: { $0.id == current }), row.takesReply else {
        return .pass
      }
      return .reply(current)
    case .digit(let digit):
      if let current, let row = rows.first(where: { $0.id == current }), !row.answers.isEmpty {
        // On a row that can be answered a digit only ever answers: one past its answers does
        // nothing, rather than start a search the user didn't mean.
        guard let answer = AgentAnswerKeys.answer(forDigit: digit, in: row) else { return .nothing }
        return .answer(answer, row: current)
      }
      // Elsewhere a digit is a search for it, as any other character is.
      return .type(String(digit))
    case .text(let text):
      return text.isEmpty ? .pass : .type(text)
    }
  }

  /// The row whose reply field still has the keys: none once the list or the filter has taken
  /// them, or once its row is no longer shown (it moved group under a collapsed heading, or a
  /// filter hid it), so the tab's keys never stay stood aside for a field that has gone.
  static func replying(_ replying: UUID?, tabHasFocus: Bool, shown: [UUID]) -> UUID? {
    guard let replying, !tabHasFocus, shown.contains(replying) else { return nil }
    return replying
  }

  /// The selection once `rows` are shown: it stays on its row while that is shown, else none.
  static func repaired(_ selected: UUID?, in rows: [AgentRow]) -> UUID? {
    guard let selected, rows.contains(where: { $0.id == selected }) else { return nil }
    return selected
  }

  /// The rows a list shows, in order: every section's, but a collapsed one's.
  static func shownRows(_ sections: [AgentsList.Section]) -> [AgentRow] {
    sections.filter { !$0.isCollapsed }.flatMap(\.rows)
  }
}
