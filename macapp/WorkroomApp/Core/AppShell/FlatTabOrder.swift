import WorkroomDomain

/// The order of a window's flat tabs (#1005), whichever target each belongs to.
///
/// Only an order. Each target's tabs, splits and focus stay its own (`TargetPanes`, ADR 0069), so
/// nothing here says whose a tab is, and moving one along the bar never changes that. A tab opened
/// since the order was last written is given its place as it is read (`naming`). One that has closed,
/// or is on its way to another target, keeps its place until it is pruned
/// (`AppStore.pruneFlatTabs`), so that it, or the run tab restarted for it, comes back to it.
struct FlatTabOrder: Equatable {
  /// What the window holds of one target it shows.
  struct Target {
    let id: TargetID
    /// Its tabs in strip order. None while its workroom is being created.
    let tabs: [TerminalTab.ID]
  }

  var slots: [FlatTabSlot] = []

  /// This order with a place for everything `targets` hold. A tab without one goes after the tab it
  /// follows in its strip, and a target's first goes last, or where its workroom's placeholder was.
  func naming(_ targets: [Target]) -> FlatTabOrder {
    var slots = slots
    var named = Set(slots)
    for target in targets {
      let creating = FlatTabSlot.creating(target.id)
      if target.tabs.isEmpty {
        if named.insert(creating).inserted { slots.append(creating) }
        continue
      }
      if named.contains(creating), let at = slots.firstIndex(of: creating) {
        if let first = target.tabs.first(where: { !named.contains(.tab($0)) }) {
          slots[at] = .tab(first)
          named.insert(.tab(first))
        } else {
          slots.remove(at: at)
        }
      }
      for tab in target.tabs where named.insert(.tab(tab)).inserted {
        slots.insert(
          .tab(tab), at: Self.place(for: tab, among: target.tabs, in: slots) ?? slots.endIndex)
      }
    }
    return FlatTabOrder(slots: slots)
  }

  /// Just after the nearest of `tabs` before `tab` that has a place, else just before the nearest
  /// after it.
  private static func place(
    for tab: TerminalTab.ID, among tabs: [TerminalTab.ID], in slots: [FlatTabSlot]
  ) -> Int? {
    guard let index = tabs.firstIndex(of: tab) else { return nil }
    for previous in tabs[..<index].reversed() {
      if let at = slots.firstIndex(of: .tab(previous)) { return at + 1 }
    }
    for next in tabs[(index + 1)...] {
      if let at = slots.firstIndex(of: .tab(next)) { return at }
    }
    return nil
  }

  /// Puts the tabs on show in `order`, which holds each of them once. A slot not on show stays after
  /// the one it follows.
  mutating func arrange(_ order: [FlatTabSlot]) {
    let shown = Set(order)
    var followers: [FlatTabSlot?: [FlatTabSlot]] = [:]
    var last: FlatTabSlot?
    for slot in slots {
      if shown.contains(slot) { last = slot } else { followers[last, default: []].append(slot) }
    }
    slots = (followers[nil] ?? []) + order.flatMap { [$0] + (followers[$0] ?? []) }
  }

  /// Gives `old`'s place to `new`, which leaves its own.
  mutating func replace(_ old: FlatTabSlot, with new: FlatTabSlot) {
    guard old != new, slots.contains(old) else { return }
    slots = slots.filter { $0 != new }.map { $0 == old ? new : $0 }
  }

  /// `target`'s saved tabs are back, as `restored` by their keys: each takes its own place, and the
  /// place of one that isn't there goes.
  mutating func resolveSaved(_ target: TargetID, restored: [String: TerminalTab.ID]) {
    // Any given a place as they came back, before this.
    let arrived = Set(restored.values.map(FlatTabSlot.tab))
    slots = slots.compactMap { slot in
      if arrived.contains(slot) { return nil }
      guard case .saved(let id, let key) = slot, id == target else { return slot }
      return restored[key].map(FlatTabSlot.tab)
    }
  }
}

/// A tab's place in a window's saved flat order: its target, and its key in that target's saved tabs
/// (`TabSession.key`), which means nothing outside the one saved layout.
struct FlatTabReference: Codable, Hashable, Sendable {
  /// `TargetID.encoded`.
  var target: String
  var key: String
}
