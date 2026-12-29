import CryptoKit
import Foundation

/// A display-only projection of dashboard readings. An incomplete inventory never changes
/// saved associations. Never use opaque IDs as labels, show raw diagnostics or keep an email.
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
    /// Retained rows stay visible in the window but cannot follow a profile across login changes.
    var invalidatedProfiles: Set<DashboardProfile> = []
    var number: Int?
    var windowLabel: String?
    var compactLabel: String?
    /// The account's name in CodexBar, such as its claude-swap alias.
    let sourceName: String?
    var label: String { windowLabel ?? sourceName ?? number.map { "Account \($0)" } ?? "Default" }
    var shortLabel: String { compactLabel ?? number.map { "Acct \($0)" } ?? "Default" }
    let measuredAt: Date?
    private let staleAfter: TimeInterval
    var windows: [Window]
    var failed: Bool
    var failureReason = DashboardSource.Failure.Reason.unknown
    var retryAfter: Date?
    /// A one-way hash of the login's email, to notice when a slot changes hands.
    let login: String?
    /// Only the domain is real.
    let email: String?
    let plan: String?
    let source: String?
    let providerWarning: String?

    init(
      provider: CodexBarDashboard.Provider, account: CodexBarDashboard.Account?, number: Int?,
      showUsed: Bool, expandedAccounts: Bool = false
    ) {
      id = ID(provider: provider.id, account: account?.id)
      self.number = number
      measuredAt = account?.updatedAt
      windows = (account?.windows ?? provider.windows).compactMap {
        Window(
          $0, provider: provider.id, showUsed: showUsed, measuredAt: account?.updatedAt,
          pace: account?.pace)
      }
      failed = account?.error != nil || windows.isEmpty
      if failed { failureReason = .providerError(provider.error?.kind) }

      // The selected provider's identity and source can belong to a different login.
      let identity = account == nil ? provider.identity : account?.identity
      let address = identity?.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let at = address.lastIndex(of: "@")
      login = at.map { _ in
        SHA256.hash(data: Data(address.lowercased().utf8)).map { String(format: "%02x", $0) }
          .joined()
      }
      email = at.flatMap { at in
        let domain = address[address.index(after: at)...]
        guard !domain.isEmpty,
          domain.allSatisfy({ $0.isLetter || $0.isNumber || ".-".contains($0) })
        else { return nil }
        return "redacted@\(domain)"
      }
      sourceName = Self.sourceName(account?.label)
      plan = DashboardFooter.displayText(identity?.plan)
      // staleAfterSeconds describes the dashboard's generatedAt, not an account's updatedAt.
      // Saved sources poll independently. Allow a ten-minute idle cswap cycle, jitter and
      // the next Workroom poll before asking the user to investigate.
      if !expandedAccounts, provider.id == "codex", account?.id.hasPrefix("codex-managed:") == true
      {
        source = "Saved Codex account"
        staleAfter = Self.savedReadingLifetime
      } else if provider.id == "claude", account?.id.hasPrefix("claude-swap:") == true {
        source = "claude-swap"
        staleAfter = Self.savedReadingLifetime
      } else {
        let selected = account == nil || account?.active == true
        source = selected ? DashboardFooter.displayText(provider.source) : nil
        staleAfter = 2 * DashboardSource.Mode.live.interval
      }
      if provider.warnings?.contains("model-breakdown-unavailable") == true {
        providerWarning = "Usage by model is unavailable."
      } else if provider.warnings?.isEmpty == false || provider.accountsError != nil {
        providerWarning = "Some provider data is unavailable."
      } else {
        providerWarning = nil
      }
    }

    /// CodexBar calls an account without a name its email or "Account 2". Our own numbers stay
    /// with the account when the list is reordered, so prefer them to its placeholders.
    private static func sourceName(_ label: String?) -> String? {
      let name = DashboardFooter.displayText(label?.trimmingCharacters(in: .whitespacesAndNewlines))
      return name?.wholeMatch(of: /Account( \d.*)?/) == nil ? name : nil
    }

    private static let savedReadingLifetime: TimeInterval = 15 * 60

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
        return failureReason.guidance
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
    private var value: Double?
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

    mutating func invert() {
      value = value.map { 100 - $0 }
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
  var profileEvidence: [DashboardProfile: DashboardProfile.Evidence] = [:]
  private(set) var linkableIDs: Set<Entry.ID>
  private(set) var partial: Bool
  /// Providers whose list in this snapshot names every account CodexBar has.
  private let completeProviders: Set<String>
  private(set) var recovery: String?

  init(_ dashboard: CodexBarDashboard) {
    linkableIDs = dashboard.linkableIDs
    let used = dashboard.host.usageBarsShowUsed ?? true
    showUsed = used
    var incomplete = dashboard.hasMalformedProviders
    var groups: [Group] = []
    var seen: Set<String> = []
    var complete: Set<String> = []
    let providers = dashboard.providers.filter(\.enabled).sorted {
      ($0.display?.sortKey ?? .max) < ($1.display?.sortKey ?? .max)
    }
    for provider in providers {
      guard !provider.id.isEmpty, seen.insert(provider.id).inserted else {
        incomplete = true
        complete.remove(provider.id)
        continue
      }
      if dashboard.listsEveryAccount(provider) { complete.insert(provider.id) }
      if case .partial = provider.inventory { incomplete = true }
      if case .unavailable = provider.inventory, provider.windows.isEmpty { incomplete = true }
      if provider.error != nil || provider.accountsError != nil {
        incomplete = true
        recovery = DashboardSource.Failure.Reason.providerError(provider.error?.kind).guidance
      }

      var entries: [Entry] = []
      let accounts = provider.accounts ?? []
      // Dashboard v1's saved Codex and claude-swap adapters augment an independent ambient
      // reading, even with an active row. Expanded inventories project the selection instead.
      let ambient = accounts.allSatisfy { account in
        (!dashboard.expandedAccounts && provider.id == "codex"
          && account.id.hasPrefix("codex-managed:"))
          || (provider.id == "claude" && account.id.hasPrefix("claude-swap:"))
      }
      if ambient, provider.error == nil {
        let entry = Entry(
          provider: provider, account: nil, number: nil, showUsed: used)
        if !entry.windows.isEmpty { entries.append(entry) }
      }
      var ids: Set<String> = []
      for (index, account) in accounts.enumerated() {
        guard !account.id.isEmpty, ids.insert(account.id).inserted else {
          incomplete = true
          continue
        }
        let entry = Entry(
          provider: provider, account: account, number: index + 1, showUsed: used,
          expandedAccounts: dashboard.expandedAccounts)
        if entry.failed {
          incomplete = true
          if recovery == nil { recovery = entry.failureReason.guidance }
        }
        entries.append(entry)
      }
      if !entries.isEmpty {
        let name = provider.name.isEmpty ? provider.id : provider.name
        groups.append(Group(id: provider.id, name: name, entries: entries))
      }
    }
    self.groups = groups
    partial = incomplete
    completeProviders = complete
  }

  /// Drop an account only when a full read lists every account its provider has. Otherwise keep
  /// the previous order and measurement for an absent or failed row, even when every provider
  /// failed. Never copy an adjacent login.
  mutating func retainReadings(
    from previous: Self?, scope: DashboardSource.Scope, failed: Bool, stableIDs: Set<Entry.ID>
  ) {
    let priorLinks = previous?.linkableIDs ?? []
    let reported = Set(groups.flatMap(\.entries).map(\.id))
    let complete = scope == .all && !failed ? completeProviders : []
    func removed(_ id: Entry.ID) -> Bool {
      id.account != nil && complete.contains(id.provider) && !reported.contains(id)
    }
    linkableIDs = linkableIDs.filter { scope.contains(.entry($0)) }
      .union(
        priorLinks.filter {
          !scope.contains(.entry($0)) || (!reported.contains($0) && !removed($0))
        })
    var merged = previous?.groups ?? []
    for group in merged.indices {
      // A reused slot may already belong to a different login. Neither a missing row nor an
      // identical display name establishes continuity. Keep unrelated filtered rows untouched.
      merged[group].entries.removeAll { entry in
        guard scope.contains(.entry(entry.id)) else { return false }
        if removed(entry.id) || entry.id.account?.hasPrefix("claude-swap:") == true { return true }
        return !entry.id.isManagedCodex && !linkableIDs.contains(entry.id)
          && !stableIDs.contains(entry.id)
      }
      for row in merged[group].entries.indices {
        var old = merged[group].entries[row]
        if previous?.showUsed != showUsed {
          for index in old.windows.indices { old.windows[index].invert() }
        }
        if scope.contains(.entry(old.id)), failed || !reported.contains(old.id) {
          old.failed = true
        }
        merged[group].entries[row] = old
      }
    }
    for group in groups where !failed {
      let updates = group.entries.filter { scope.contains(.entry($0.id)) }
      guard !updates.isEmpty else { continue }
      let index = merged.firstIndex(where: { $0.id == group.id }) ?? merged.count
      if index == merged.count {
        merged.append(Group(id: group.id, name: group.name, entries: []))
      }
      var entries = merged[index].entries
      for var entry in updates {
        if let row = entries.firstIndex(where: { $0.id == entry.id }) {
          entry.number = entries[row].number
          if entry.failed {
            entries[row].failed = true
            guard entries[row].windows.isEmpty else { continue }
            entry.invalidatedProfiles = entries[row].invalidatedProfiles
          } else if let measured = entries[row].measuredAt, !entries[row].windows.isEmpty,
            (entry.measuredAt ?? .distantPast) < measured
          {
            // An older cache cannot replace a newer measurement or clear its failure state.
            continue
          }
          entries[row] = entry
        } else {
          if entry.number != nil { entry.number = (entries.compactMap(\.number).max() ?? 0) + 1 }
          entries.append(entry)
        }
      }
      merged[index].entries = entries
    }
    merged.removeAll { $0.entries.isEmpty }
    partial = failed || partial || merged.contains { $0.entries.contains(where: \.failed) }
    guard scope == .all, !partial else {
      groups = merged
      return
    }
    // Only a complete inventory establishes order. Keep the merged measurements and account
    // numbers attached to their identities, including when a new account moves to the front.
    let readings = Dictionary(uniqueKeysWithValues: merged.flatMap(\.entries).map { ($0.id, $0) })
    for index in groups.indices {
      groups[index].entries = groups[index].entries.map { readings[$0.id] ?? $0 }
    }
  }

  mutating func apply(_ schedule: DashboardSchedule, filtering: DashboardSource.Filtering) {
    recovery = schedule.recovery
    if recovery != nil { partial = true }
    for group in groups.indices {
      for row in groups[group].entries.indices {
        let id = groups[group].entries[row].id
        groups[group].entries[row].failureReason = schedule.reason(for: id)
        groups[group].entries[row].retryAfter = schedule.cooldown(filtering.scope(for: .entry(id)))
      }
    }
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
