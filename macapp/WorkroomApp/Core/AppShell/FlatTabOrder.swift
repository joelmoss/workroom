import Foundation
import WorkroomDomain

/// One place in a window's flat tab order (#1005).
enum FlatTabSlot: Hashable {
  /// An open tab. One that has closed keeps its place until `FlatTabOrder.pruned`, so a run tab
  /// restarted in the meantime takes it.
  case tab(TerminalTab.ID)
  /// A tab of a target that hasn't been restored yet, by its key in the saved layout: the target's
  /// remote host isn't reachable, or hasn't said what its layout is.
  case saved(TargetID, key: String)
  /// A workroom being created, which has no terminal yet. Its first tab takes this place.
  case creating(TargetID)
}

extension TargetID {
  /// Whether this target's flat tabs stand together after its name, which folds them away: every
  /// target's but a standalone terminal, which is one tab, and a workroom with no name yet (#1005).
  var groupsFlatTabs: Bool {
    switch self {
    case .root, .workroom, .terminalGroup: true
    case .standalone, .creation: false
    }
  }
}

/// The order of every tab in a window with flat tabs on, whichever target each belongs to (#1005).
///
/// Only an order. Each target's tabs, splits and focus stay its own (`TargetPanes`, ADR 0069), and
/// this is brought in line with them on every read (`reconciled(with:)`): a tab it doesn't name
/// goes after its target's last, a tab that has closed isn't shown, and split members and a target's
/// tabs sit together.
struct FlatTabOrder: Equatable {
  /// What a window holds of one target, in its grouped (workroom tab) order.
  struct Target {
    let id: TargetID
    /// Its tabs in strip order.
    let tabs: [TerminalTab.ID]
    let splits: PaneSplitGroups<TerminalTab.ID>
    /// Which workroom split it is in, nil for none.
    let workroomSplit: Int?
    /// It has no terminal because its workroom is still being created.
    var isCreating = false
    /// The keys of its saved tabs, when it hasn't been restored yet.
    var savedKeys: [String] = []
  }

  var slots: [FlatTabSlot] = []

  /// This order holding exactly what `targets` hold, with every split's and target's tabs together.
  func reconciled(with targets: [Target]) -> FlatTabOrder {
    var ownerOf: [TerminalTab.ID: Int] = [:]
    for (index, target) in targets.enumerated() {
      for tab in target.tabs { ownerOf[tab] = index }
    }
    let indexOf = Dictionary(
      targets.enumerated().map { ($0.element.id, $0.offset) },
      uniquingKeysWith: { first, _ in first })
    var named = Set(
      slots.compactMap { slot -> TerminalTab.ID? in
        if case .tab(let id) = slot { id } else { nil }
      })

    // A placeholder gives its place to its target's first tab this order doesn't name yet.
    var result: [FlatTabSlot] = []
    result.reserveCapacity(slots.count)
    var placed: Set<FlatTabSlot> = []
    for slot in slots {
      var slot = slot
      switch slot {
      case .tab: break
      case .saved(let id, _):
        if let index = indexOf[id], !targets[index].tabs.isEmpty { continue }
      case .creating(let id):
        if let index = indexOf[id], !targets[index].tabs.isEmpty {
          guard let first = targets[index].tabs.first(where: { !named.contains($0) }) else {
            continue
          }
          named.insert(first)
          slot = .tab(first)
        }
      }
      if placed.insert(slot).inserted { result.append(slot) }
    }

    for (index, target) in targets.enumerated() {
      for tab in target.tabs where named.insert(tab).inserted {
        let last = result.lastIndex {
          if case .tab(let id) = $0 { ownerOf[id] == index } else { false }
        }
        result.insert(.tab(tab), at: last.map { $0 + 1 } ?? result.endIndex)
      }
      for key in target.savedKeys {
        let slot = FlatTabSlot.saved(target.id, key: key)
        if placed.insert(slot).inserted { result.append(slot) }
      }
      let creating = FlatTabSlot.creating(target.id)
      if target.isCreating, target.tabs.isEmpty, placed.insert(creating).inserted {
        result.append(creating)
      }
    }
    return FlatTabOrder(slots: Self.gathered(result, targets: targets, ownerOf: ownerOf))
  }

  /// `slots` with each terminal split's tabs in pane order as one run, then each target's tabs, and
  /// then the tabs of each workroom split's targets. Each keeps the runs before it whole,
  /// since a terminal split's tabs are all one target's, and a target is in one workroom split.
  private static func gathered(
    _ slots: [FlatTabSlot], targets: [Target], ownerOf: [TerminalTab.ID: Int]
  ) -> [FlatTabSlot] {
    var slots = gathered(
      slots, runs: targets.flatMap(\.splits.groups).map { $0.tabIDs.map(FlatTabSlot.tab) })
    func target(of slot: FlatTabSlot) -> TargetID? {
      switch slot {
      case .tab(let id): ownerOf[id].map { targets[$0].id }
      case .saved(let id, _), .creating(let id): id
      }
    }
    slots = gathered(slots) { slot in
      target(of: slot).flatMap { $0.groupsFlatTabs ? $0 : nil }
    }
    guard targets.contains(where: { $0.workroomSplit != nil }) else { return slots }
    let splitOf = Dictionary(
      targets.compactMap { target in target.workroomSplit.map { (target.id, $0) } },
      uniquingKeysWith: { first, _ in first })
    return gathered(slots) { target(of: $0).flatMap { splitOf[$0] } }
  }

  /// `slots` with those of each `key` together, in the order they are in.
  private static func gathered<Key: Hashable>(
    _ slots: [FlatTabSlot], by key: (FlatTabSlot) -> Key?
  ) -> [FlatTabSlot] {
    var runs: [Key: [FlatTabSlot]] = [:]
    for slot in slots {
      if let key = key(slot) { runs[key, default: []].append(slot) }
    }
    return gathered(slots, runs: Array(runs.values))
  }

  /// `slots` with each of `runs`, which share no slot, together where its first one was: the rule
  /// `PaneSplitGroups.normalized` keeps for a strip.
  private static func gathered(_ slots: [FlatTabSlot], runs: [[FlatTabSlot]]) -> [FlatTabSlot] {
    guard !runs.isEmpty else { return slots }
    var runOf: [FlatTabSlot: Int] = [:]
    for (index, run) in runs.enumerated() {
      for slot in run { runOf[slot] = index }
    }
    var emitted: Set<Int> = []
    return slots.flatMap { slot -> [FlatTabSlot] in
      guard let run = runOf[slot] else { return [slot] }
      return emitted.insert(run).inserted ? runs[run] : []
    }
  }

  /// Puts the tabs on screen in `order`, which holds each of them once. A slot not on screen stays
  /// after the one it follows.
  mutating func arrange(_ order: [FlatTabSlot]) {
    let shown = Set(order)
    var followers: [FlatTabSlot?: [FlatTabSlot]] = [:]
    var last: FlatTabSlot?
    for slot in slots {
      if shown.contains(slot) { last = slot } else { followers[last, default: []].append(slot) }
    }
    slots = (followers[nil] ?? []) + order.flatMap { [$0] + (followers[$0] ?? []) }
  }

  /// Puts `tab` just after `anchor`, when this order holds that one.
  mutating func place(_ tab: TerminalTab.ID, after anchor: TerminalTab.ID) {
    guard tab != anchor, slots.contains(.tab(anchor)) else { return }
    slots.removeAll { $0 == .tab(tab) }
    guard let at = slots.firstIndex(of: .tab(anchor)) else { return }
    slots.insert(.tab(tab), at: at + 1)
  }

  /// Forgets where `tabs` are, so that each goes after its target's last.
  mutating func forget(_ tabs: [TerminalTab.ID]) {
    let tabs = Set(tabs.map(FlatTabSlot.tab))
    slots.removeAll(where: tabs.contains)
  }

  /// Gives `old`'s place to `new`, which leaves its own.
  mutating func replace(_ old: FlatTabSlot, with new: FlatTabSlot) {
    guard old != new, slots.contains(old) else { return }
    slots.removeAll { $0 == new }
    slots = slots.map { $0 == old ? new : $0 }
  }

  /// `target`'s saved tabs have been restored: each takes its place as `restored[key]`, and one
  /// that didn't come back goes.
  mutating func resolveSaved(_ target: TargetID, restored: [String: TerminalTab.ID]) {
    slots = slots.compactMap { slot in
      guard case .saved(target, let key) = slot else { return slot }
      return restored[key].map(FlatTabSlot.tab)
    }
  }

  /// Without the closed tabs, those `isOpen` says no to.
  func pruned(isOpen: (TerminalTab.ID) -> Bool) -> FlatTabOrder {
    FlatTabOrder(
      slots: slots.filter {
        if case .tab(let id) = $0 { isOpen(id) } else { true }
      })
  }

  /// Which tab of `restored` stands for each of `held`'s, by key. A remote workroom's host can hand
  /// back a layout another Mac wrote, whose keys are its own, so a tab with no key in common is
  /// matched by what it shows (`HostLayout.identity`), each once.
  static func keys(of held: TargetSession, in restored: TargetSession) -> [String: String] {
    let theirs = Set(restored.tabs.map(\.key))
    var matches: [String: String] = [:]
    var taken: Set<String> = []
    for tab in held.tabs where theirs.contains(tab.key) {
      matches[tab.key] = tab.key
      taken.insert(tab.key)
    }
    var byIdentity: [String: [String]] = [:]
    for tab in restored.tabs where !taken.contains(tab.key) {
      if let identity = HostLayout.identity(of: tab) {
        byIdentity[identity, default: []].append(tab.key)
      }
    }
    for tab in held.tabs where matches[tab.key] == nil {
      guard let identity = HostLayout.identity(of: tab), var keys = byIdentity[identity],
        !keys.isEmpty
      else { continue }
      matches[tab.key] = keys.removeFirst()
      byIdentity[identity] = keys
    }
    return matches
  }
}

/// A tab's place in a window's saved flat order: its target, and its key in that target's saved
/// tabs (`TabSession.key`), which mean nothing outside the one saved layout.
struct FlatTabReference: Codable, Hashable, Sendable {
  /// `TargetID.encoded`.
  var target: String
  var key: String
}
