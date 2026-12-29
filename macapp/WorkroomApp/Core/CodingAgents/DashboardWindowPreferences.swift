import Foundation

/// Workroom presentation only. Settings and pane matching always start from the full inventory.
struct DashboardWindowPreferences: Codable, Equatable {
  private struct Choice: Codable, Equatable {
    var visible = true
    var label: String?
  }

  private enum CodingKeys: CodingKey { case accounts, providers, orders }
  private var accounts: [String: Choice] = [:]
  private var providers: [String] = []
  private var orders: [String: [String]] = [:]
  private var temporary: [UUID: Choice] = [:]
  private var snapshotOrders: [String: [UUID]] = [:]

  private subscript(entry: DashboardFooter.Entry) -> Choice {
    get {
      if let key = entry.preferenceKey { return accounts[key] ?? Choice() }
      return temporary[entry.snapshotID] ?? Choice()
    }
    set {
      let choice = newValue == Choice() ? nil : newValue
      if let key = entry.preferenceKey {
        accounts[key] = choice
      } else {
        temporary[entry.snapshotID] = choice
      }
    }
  }

  func settingsGroups(_ inventory: DashboardFooter) -> [DashboardFooter.Group] {
    inventory.groups.sorted {
      (providers.firstIndex(of: $0.id) ?? .max) < (providers.firstIndex(of: $1.id) ?? .max)
    }.map { group in
      var entries = group.entries
      if let snapshot = snapshotOrders[group.id], snapshot.count == entries.count,
        Set(snapshot) == Set(entries.map(\.snapshotID))
      {
        entries.sort {
          (snapshot.firstIndex(of: $0.snapshotID) ?? .max)
            < (snapshot.firstIndex(of: $1.snapshotID) ?? .max)
        }
      } else if let order = orders[group.id] {
        // Leave rows without a key in CodexBar's positions. New accounts follow the customised
        // ones in their original order (Swift's sort is stable).
        func rank(_ entry: DashboardFooter.Entry) -> Int {
          entry.preferenceKey.flatMap { order.firstIndex(of: $0) } ?? .max
        }
        var sorted = entries.filter { $0.preferenceKey != nil }.sorted {
          rank($0) < rank($1)
        }.makeIterator()
        for index in entries.indices where entries[index].preferenceKey != nil {
          if let entry = sorted.next() { entries[index] = entry }
        }
      }
      var copy = group
      copy.entries = entries
      return copy
    }
  }

  var hasCustomOrder: Bool {
    !providers.isEmpty || !orders.isEmpty || !snapshotOrders.isEmpty
  }

  mutating func restoreOrder() {
    providers = []
    orders = [:]
    snapshotOrders = [:]
  }

  mutating func orderProviders(_ groups: [DashboardFooter.Group]) {
    providers = replacingPresent(providers, with: groups.map(\.id))
  }

  mutating func orderAccounts(_ entries: [DashboardFooter.Entry]) {
    guard let provider = entries.first?.id.provider,
      entries.allSatisfy({ $0.id.provider == provider })
    else { return }
    let keys = entries.compactMap(\.preferenceKey)
    if keys.count > 1 {
      orders[provider] = replacingPresent(orders[provider] ?? [], with: keys)
    }
    if keys.count != entries.count {
      snapshotOrders[provider] = entries.map(\.snapshotID)
    }
  }

  /// A partial inventory can't remove absent accounts or providers from a saved order.
  private func replacingPresent(_ previous: [String], with current: [String]) -> [String] {
    let present = Set(current)
    var replacements = current.makeIterator()
    let merged = previous.map { present.contains($0) ? replacements.next() ?? $0 : $0 }
    return merged + Array(replacements)
  }

  func window(_ inventory: DashboardFooter) -> DashboardFooter {
    var footer = inventory
    footer.groups = settingsGroups(inventory).compactMap { group in
      var used: Set<String> = []
      let entries = group.entries.filter(isVisible).map { entry in
        var copy = entry
        let label = self[entry].label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base = label.isEmpty ? entry.sourceName ?? entry.shortLabel : label
        var compact = base.count > 8 ? String(base.prefix(7)) + "…" : base
        var suffix = 1
        while !used.insert(compact.lowercased()).inserted {
          suffix += 1
          let end = " #\(suffix)"
          compact = String(base.prefix(max(0, 8 - end.count))) + end
        }
        copy.compactLabel = compact
        copy.windowLabel = label.isEmpty ? nil : label
        return copy
      }
      guard !entries.isEmpty else { return nil }
      return DashboardFooter.Group(id: group.id, name: group.name, entries: entries)
    }
    return footer
  }

  func isVisible(_ entry: DashboardFooter.Entry) -> Bool {
    self[entry].visible
  }

  func label(for entry: DashboardFooter.Entry) -> String {
    self[entry].label ?? ""
  }

  mutating func setVisible(_ visible: Bool, for entry: DashboardFooter.Entry) {
    self[entry].visible = visible
  }

  mutating func setLabel(_ label: String, for entry: DashboardFooter.Entry) {
    self[entry].label = label.isEmpty ? nil : label
  }
}

extension DashboardFooter.Entry.ID {
  /// Dashboard v1's managed Codex UUID survives renames. Ambient readings, reusable cswap
  /// slots and unknown adapters have no such guarantee, even if their labels look unique.
  var isManagedCodex: Bool {
    let prefix = "codex-managed:"
    guard provider == "codex", let account, account.hasPrefix(prefix) else { return false }
    return UUID(uuidString: String(account.dropFirst(prefix.count))) != nil
  }
}

extension DashboardFooter.Entry {
  enum InspectorID: Hashable {
    case account(ID)
    case reading(UUID)
  }

  var inspectorID: InspectorID {
    preferenceKey == nil ? .reading(snapshotID) : .account(id)
  }

  /// Where the user's choices for this account are saved, or nil when nothing says whose login it
  /// is. A cswap slot or the default login can change hands, so its key includes the login. The
  /// slot stays in the key too: cswap can hold one email in two organisations.
  var preferenceKey: String? {
    if id.isManagedCodex, let account = id.account { return "\(id.provider):\(account)" }
    return login.map { "\(id.provider):\(id.account ?? "default"):\($0)" }
  }
}
