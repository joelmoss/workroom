import Foundation

/// A display-only projection of a single dashboard. An incomplete inventory never changes
/// saved associations. Never use opaque IDs as labels or show raw diagnostics.
struct DashboardFooter: Sendable {
  private static let maximumAge: TimeInterval = 24 * 3600

  private static func displayText(_ text: String?) -> String? {
    guard let text, !text.isEmpty, !text.contains("@"), !text.contains("/") else { return nil }
    return text
  }

  struct Group: Identifiable, Sendable {
    let id: String
    let snapshotID = UUID()
    let name: String
    var entries: [Entry]

    func name(for entry: Entry) -> String {
      if entries.contains(where: { $0.id != entry.id && $0.label == entry.label }) {
        return "\(name) \(entry.label) (\(entry.shortLabel))"
      }
      return "\(name) \(entry.label)"
    }

    func spoken(
      _ entry: Entry, now: Date, showUsed: Bool, loading: Bool, highlighted: Bool
    ) -> String {
      var parts =
        entries.count == 1 ? ["\(name) quota", entry.label] : ["\(name(for: entry)) quota"]
      if highlighted { parts.append("Focused pane") }
      if loading { parts.append("Checking usage…") }
      if let warning = entry.warning(at: now) { parts.append(warning) }
      if let warning = entry.providerWarning { parts.append(warning) }
      for window in entry.windows {
        parts.append("\(window.spokenLabel) quota \(window.valueText(at: now, showUsed: showUsed))")
      }
      parts.append(entry.age(at: now))
      return parts.joined(separator: ". ")
    }
  }

  struct Entry: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
      let provider: String
      let account: String?
    }

    let id: ID
    let snapshotID = UUID()
    let number: Int?
    var windowLabel: String?
    var compactLabel: String?
    var label: String { windowLabel ?? number.map { "Account \($0)" } ?? "Default" }
    var shortLabel: String { compactLabel ?? number.map { "Acct \($0)" } ?? "Default" }
    let measuredAt: Date?
    let staleAfter: TimeInterval
    let windows: [Window]
    let failed: Bool
    let email: String?
    let plan: String?
    let source: String?
    let providerWarning: String?

    init(
      provider: CodexBarDashboard.Provider, account: CodexBarDashboard.Account?, number: Int?,
      staleAfter: TimeInterval, showUsed: Bool
    ) {
      id = ID(provider: provider.id, account: account?.id)
      self.number = number
      self.staleAfter = staleAfter
      measuredAt = account?.updatedAt
      windows = (account?.windows ?? provider.windows).compactMap {
        Window(
          $0, provider: provider.id, showUsed: showUsed, measuredAt: account?.updatedAt,
          pace: account?.pace)
      }
      failed = account?.error != nil || windows.isEmpty

      // The selected provider's identity and source can belong to a different login.
      let identity = account == nil ? provider.identity : account?.identity
      email = identity?.accountEmail.flatMap { address in
        guard address.hasPrefix("redacted@"), address.filter({ $0 == "@" }).count == 1,
          address.count > "redacted@".count,
          address.allSatisfy({ $0.isLetter || $0.isNumber || "@.-".contains($0) })
        else { return nil }
        return address
      }
      plan = DashboardFooter.displayText(identity?.plan)
      if provider.id == "codex", account?.id.hasPrefix("codex-managed:") == true {
        source = "Saved Codex account"
      } else if provider.id == "claude", account?.id.hasPrefix("claude-swap:") == true {
        source = "claude-swap"
      } else if account == nil || account?.active == true {
        source = DashboardFooter.displayText(provider.source)
      } else {
        source = nil
      }
      if provider.warnings?.contains("model-breakdown-unavailable") == true {
        providerWarning = "Usage by model is unavailable."
      } else if provider.warnings?.isEmpty == false || provider.accountsError != nil {
        providerWarning = "Some provider data is unavailable."
      } else {
        providerWarning = nil
      }
    }

    enum Freshness: Sendable {
      case unverified, current, stale, expired
    }

    func freshness(at now: Date) -> Freshness {
      guard let measuredAt, measuredAt <= now else { return .unverified }
      let elapsed = now.timeIntervalSince(measuredAt)
      if elapsed >= DashboardFooter.maximumAge { return .expired }
      return elapsed >= staleAfter ? .stale : .current
    }

    func dimmed(at now: Date) -> Bool {
      failed || freshness(at: now) != .current
    }

    func warning(at now: Date) -> String? {
      if freshness(at: now) == .expired {
        return "Usage unavailable. The last reading is at least 24 hours old."
      }
      if failed || !windows.contains(where: { $0.percentage(at: now) != nil }) {
        return "Latest reading unavailable. Check this account in CodexBar."
      }
      if freshness(at: now) == .stale {
        return "This reading is stale. Check usage in CodexBar."
      }
      return nil
    }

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
    let paceSummary: String?
    let quota: CodingAgentQuotaWindow?
    private let value: Double?
    private let expiresAt: Date?

    init?(
      _ row: CodexBarDashboard.Window, provider: String, showUsed: Bool, measuredAt: Date?,
      pace: CodexBarDashboard.Pace?
    ) {
      guard !row.kind.isEmpty, row.idle != true else { return nil }
      expiresAt = measuredAt?.addingTimeInterval(DashboardFooter.maximumAge)
      let kind = row.kind
      reset = row.resetAt
      let knownAgent = provider == "claude" || provider == "codex"
      switch kind {
      case "session":
        title = "Session"
        spokenLabel = knownAgent ? "5h" : title
        paceSummary = DashboardFooter.displayText(pace?.primary?.summary)
      case "weekly":
        title = "Weekly"
        spokenLabel = "wk"
        paceSummary = DashboardFooter.displayText(pace?.secondary?.summary)
      default:
        title = DashboardFooter.displayText(row.label ?? kind.capitalized) ?? "Quota"
        spokenLabel = title
        paceSummary = DashboardFooter.displayText(
          kind == "tertiary" ? pace?.tertiary?.summary : nil)
      }
      guard let used = row.usedPercent ?? row.remainingPercent.map({ 100 - $0 }) else {
        value = nil
        quota = nil
        return
      }
      guard (0...100).contains(used) else { return nil }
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
      if let expiresAt, expiresAt <= now { return nil }
      if let reset, reset <= now { return nil }
      return value
    }

    func valueText(at now: Date, showUsed: Bool) -> String {
      guard let percentage = percentage(at: now) else {
        if let reset, reset <= now { return "reset" }
        return "unknown"
      }
      return "\(Int(percentage.rounded()))% \(showUsed ? "used" : "remaining")"
    }
  }

  let showUsed: Bool
  var groups: [Group]
  let partial: Bool
  let linkableIDs: Set<Entry.ID>
  var profileEvidence: [DashboardProfile: DashboardProfile.Evidence] = [:]
  var awaitingReading: Set<DashboardProfile> = []

  init(_ dashboard: CodexBarDashboard) {
    linkableIDs = dashboard.linkableIDs
    let used = dashboard.host.usageBarsShowUsed ?? true
    // A cache check can be more frequent than a live collection.
    let threshold = dashboard.staleAfterSeconds.flatMap { $0 > 0 ? TimeInterval($0) : nil }
    let staleAfter = threshold ?? 2 * 180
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
      let accounts = provider.accounts ?? []
      // Dashboard v1's saved Codex and claude-swap adapters augment an independent ambient
      // reading, even with an active row. Expanded inventories project the selection instead.
      let ambient = accounts.allSatisfy { account in
        (provider.id == "codex" && account.id.hasPrefix("codex-managed:"))
          || (provider.id == "claude" && account.id.hasPrefix("claude-swap:"))
      }
      if ambient, provider.error == nil {
        let entry = Entry(
          provider: provider, account: nil, number: nil, staleAfter: staleAfter, showUsed: used)
        if !entry.windows.isEmpty { entries.append(entry) }
      }
      var ids: Set<String> = []
      for (index, account) in accounts.enumerated() {
        guard !account.id.isEmpty, ids.insert(account.id).inserted else {
          incomplete = true
          continue
        }
        let entry = Entry(
          provider: provider, account: account, number: index + 1, staleAfter: staleAfter,
          showUsed: used)
        if entry.failed { incomplete = true }
        entries.append(entry)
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

extension DashboardFooter {
  struct Section: Identifiable {
    let group: Group
    let entries: ArraySlice<Entry>
    var id: String { group.id }
  }

  struct Layout {
    var inline: [Section] = []
    var overflow: [Section] = []
    var overflowCount: Int { overflow.reduce(0) { $0 + $1.entries.count } }
  }

  /// Keep the whole visible group for labelling, even when only its first account fits inline.
  func layout(showing count: Int) -> Layout {
    var layout = Layout()
    var remaining = count
    for group in groups {
      let shown = group.entries.prefix(remaining)
      let hidden = group.entries.dropFirst(shown.count)
      if !shown.isEmpty { layout.inline.append(Section(group: group, entries: shown)) }
      if !hidden.isEmpty { layout.overflow.append(Section(group: group, entries: hidden)) }
      remaining -= shown.count
    }
    return layout
  }
}
