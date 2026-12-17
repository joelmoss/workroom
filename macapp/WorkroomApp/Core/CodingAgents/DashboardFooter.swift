import Foundation

/// A display-only projection of a single dashboard. An incomplete inventory never changes
/// saved associations. Don't carry identities, opaque IDs as labels, or raw errors into the UI.
struct DashboardFooter: Sendable {
  struct Group: Identifiable, Sendable {
    let id: String
    let name: String
    let entries: [Entry]
  }

  struct Entry: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
      let provider: String
      let account: String?
    }

    let id: ID
    let number: Int?
    var label: String { number.map { "Account \($0)" } ?? "Default" }
    var shortLabel: String { number.map { "Acct \($0)" } ?? "Default" }
    let measuredAt: Date?
    let windows: [Window]
    let failed: Bool

    func age(at now: Date) -> String {
      guard let measuredAt, measuredAt <= now else { return "Reading age unverified" }
      if now.timeIntervalSince(measuredAt) < 60 { return "Updated just now" }
      let age = RelativeDateTimeFormatter().localizedString(for: measuredAt, relativeTo: now)
      return "Updated \(age)"
    }
  }

  struct Window: Sendable {
    let spokenLabel: String
    let title: String
    let reset: Date?
    let quota: CodingAgentQuotaWindow?
    private let value: Double

    init?(_ row: CodexBarDashboard.Window, provider: String, showUsed: Bool) {
      guard !row.kind.isEmpty, row.idle != true else { return nil }
      let kind = row.kind
      reset = row.resetAt
      let knownAgent = provider == "claude" || provider == "codex"
      switch kind {
      case "session":
        title = "Session"
        spokenLabel = knownAgent ? "5h" : title
      case "weekly":
        title = "Weekly"
        spokenLabel = "wk"
      default:
        title = row.label ?? kind.capitalized
        spokenLabel = title
      }
      guard let used = row.usedPercent ?? row.remainingPercent.map({ 100 - $0 }),
        (0...100).contains(used)
      else { return nil }
      if let remaining = row.remainingPercent {
        guard (0...100).contains(remaining), abs(used + remaining - 100) < 0.0001 else {
          return nil
        }
      }
      value = showUsed ? used : 100 - used
      if let reset, knownAgent, ["session", "weekly"].contains(kind) {
        quota = CodingAgentQuotaWindow(
          kind: kind == "session" ? .fiveHour : .weekly, usedPercentage: used,
          duration: kind == "session" ? 5 * 3600 : 7 * 86400, resetsAt: reset)
      } else {
        quota = nil
      }
    }

    func percentage(at now: Date) -> Double? {
      if let reset, reset <= now { return nil }
      return value
    }
  }

  let showUsed: Bool
  let groups: [Group]
  let partial: Bool

  init(_ dashboard: CodexBarDashboard) {
    let used = dashboard.host.usageBarsShowUsed ?? true
    showUsed = used
    var incomplete = dashboard.hasMalformedProviders
    var groups: [Group] = []
    var seen: Set<String> = []
    let providers = dashboard.providers.filter(\.enabled).sorted {
      ($0.display?.sortKey ?? .max) < ($1.display?.sortKey ?? .max)
    }
    for provider in providers {
      guard !provider.id.isEmpty, seen.insert(provider.id).inserted else {
        incomplete = true
        continue
      }
      if case .partial = provider.inventory { incomplete = true }
      if provider.error != nil || provider.accountsError != nil { incomplete = true }

      var entries: [Entry] = []
      func displayWindows(_ rows: [CodexBarDashboard.Window]) -> [Window] {
        rows.compactMap { Window($0, provider: provider.id, showUsed: used) }
      }
      let accounts = provider.accounts ?? []
      // Dashboard v1's saved Codex and claude-swap adapters augment an independent ambient
      // reading, even with an active row. Expanded inventories project the selection instead.
      let ambient = accounts.allSatisfy { account in
        (provider.id == "codex" && account.id.hasPrefix("codex-managed:"))
          || (provider.id == "claude" && account.id.hasPrefix("claude-swap:"))
      }
      if ambient, provider.error == nil {
        let windows = displayWindows(provider.windows)
        if !windows.isEmpty {
          entries.append(
            Entry(
              id: .init(provider: provider.id, account: nil), number: nil,
              measuredAt: nil, windows: windows, failed: false))
        }
      }
      var ids: Set<String> = []
      for (index, account) in accounts.enumerated() {
        guard !account.id.isEmpty, ids.insert(account.id).inserted else {
          incomplete = true
          continue
        }
        let windows = displayWindows(account.windows)
        let failed = account.error != nil || windows.isEmpty
        if failed { incomplete = true }
        entries.append(
          Entry(
            id: .init(provider: provider.id, account: account.id), number: index + 1,
            measuredAt: account.updatedAt, windows: windows, failed: failed))
      }
      if !entries.isEmpty {
        let name = provider.name.isEmpty ? provider.id : provider.name
        groups.append(Group(id: provider.id, name: name, entries: entries))
      }
    }
    self.groups = groups
    partial = incomplete
  }
}
