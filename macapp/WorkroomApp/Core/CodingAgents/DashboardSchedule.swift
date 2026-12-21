import AppKit
import Combine
import Foundation

/// A single collection policy shared by all windows and panes.
struct DashboardSource {
  enum Scope: Hashable {
    case all
    case provider(String)
    case entry(DashboardFooter.Entry.ID)

    func contains(_ target: Scope) -> Bool {
      if self == .all || self == target { return true }
      if case .provider(let id) = self, case .entry(let entry) = target {
        return entry.provider == id
      }
      return false
    }
  }

  enum Filtering {
    case none, provider, entry

    func scope(for target: Scope) -> Scope {
      if self == .none { return .all }
      if self == .provider, case .entry(let id) = target { return .provider(id.provider) }
      return target
    }
  }

  struct Failure {
    enum Reason {
      case authentication, offline, unknown

      static func providerError(_ kind: String?) -> Self {
        switch kind {
        case "authentication", "interactionRequired": .authentication
        case "network", "offline": .offline
        default: .unknown
        }
      }

      var guidance: String {
        switch self {
        case .authentication: "Sign in again in CodexBar, then refresh usage."
        case .offline: "Check your internet connection, then refresh usage."
        case .unknown: "Latest reading unavailable. Check this account in CodexBar."
        }
      }
    }
    var reason: Reason
    var retryAfter: Date?
  }

  enum Mode {
    case cached, live, sharingDisabled

    var interval: TimeInterval { self == .cached ? 60 : 180 }
  }

  struct Request {
    let mode: Mode
    let manual: Bool
    /// Which details requested the refresh, independently of the source's filtering support.
    let entry: DashboardFooter.Entry.ID?
    let scope: Scope
  }

  struct Check {
    enum Outcome { case success, failed, timedOut }
    let request: Request
    let date: Date
    let outcome: Outcome
  }

  struct Pending {
    static let timeout: TimeInterval = 30
    let id = UUID()
    let request: Request
    let started: Date
    let generation: UUID
    var deadline: Date { started.addingTimeInterval(Self.timeout) }
  }

  typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> AnyCancellable
  let mode: Mode
  let filtering: Filtering
  /// Extra identities guaranteed by the synthetic source for this generation only.
  let stableIDs: Set<DashboardFooter.Entry.ID>
  let schedule: Schedule
  /// Synthetic structured errors only. Dashboard v1 account error strings are private prose.
  let failure: (Scope) -> Failure
  let read: @MainActor (Request) async -> CodexBarDashboard?

  init(
    mode: Mode,
    filtering: Filtering = .none,
    stableIDs: Set<DashboardFooter.Entry.ID> = [],
    schedule: @escaping Schedule = { delay, fire in
      let task = Task { @MainActor in
        try await Task.sleep(for: .seconds(delay))
        if !Task.isCancelled { fire() }
      }
      return AnyCancellable { task.cancel() }
    },
    failure: @escaping (Scope) -> Failure = { _ in Failure(reason: .unknown) },
    read: @escaping @MainActor (Request) async -> CodexBarDashboard?
  ) {
    self.mode = mode
    self.filtering = filtering
    self.stableIDs = stableIDs
    self.failure = failure
    self.schedule = schedule
    self.read = read
  }

  @MainActor
  static func observeResume(_ refresh: @escaping @MainActor () -> Void) -> AnyCancellable {
    let wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
    let active = NotificationCenter.default.publisher(
      for: NSApplication.didBecomeActiveNotification)
    return wake.merge(with: active).receive(on: DispatchQueue.main).sink { _ in refresh() }
  }
}

/// Only fixed labels, numeric version components, dates and counts can reach the clipboard.
/// Even a valid version's build and prerelease identifiers can contain private information.
struct DashboardDiagnostics {
  let connection: String
  let source: String
  let version: String
  let mode: String
  let checked: Date?
  let accounts: String
  let guidance: String?

  /// Keep copied reports independent of the user's date format and time zone.
  var text: String {
    """
    Connection: \(connection)
    Source: \(source)
    Version: \(version)
    Mode: \(mode)
    Last check: \(checked?.ISO8601Format() ?? "Never")
    Accounts: \(accounts)
    """
  }
}

extension DashboardDiagnostics {
  init(
    mode: DashboardSource.Mode?, version: SemanticVersion?, installation: CodexBarInstallation?,
    checked: Date?, loading: Bool,
    footer: DashboardFooter?, now: Date, recovery: String?
  ) {
    let entries = footer?.groups.flatMap(\.entries) ?? []
    let available = entries.filter { entry in
      !entry.failed && entry.windows.contains { $0.percentage(at: now) != nil }
    }.count
    let missing = footer == nil || (entries.isEmpty && footer?.partial == true)
    self.checked = checked
    self.version = (installation?.version ?? version)?.dashboardDiagnosticVersion ?? "Unknown"
    source = installation?.source.title ?? (mode == nil ? "Selected CLI" : "Synthetic dashboard")
    self.mode =
      switch mode {
      case .cached: "Cached"
      case .live: "Live"
      case .sharingDisabled: "Sharing disabled"
      case nil: "One shot"
      }
    let state: String
    if mode == .sharingDisabled {
      state = "Paused"
      guidance = "Enable CLI usage sharing in CodexBar to read its cached usage."
    } else if loading {
      state = "Checking"
      guidance = nil
    } else if checked == nil {
      state = "Not checked"
      guidance = nil
    } else if missing || (!entries.isEmpty && available == 0) {
      state = "Unavailable"
      guidance = recovery ?? "Check your accounts in CodexBar."
    } else {
      state = footer?.partial == true || available < entries.count ? "Partial" : "Connected"
      guidance = entries.isEmpty ? "Add accounts in CodexBar to see usage." : recovery
    }
    let counts = "\(available) available, \(entries.count - available) unavailable"
    connection = state
    accounts = missing ? "Inventory unavailable" : counts
  }
}

/// Keep retry history even when a source can only return the entire dashboard. Incidental
/// failures while refreshing a sibling can extend a provider cooldown but don't advance backoff.
struct DashboardSchedule {
  private static let maximumBackoff: TimeInterval = 30 * 60
  private static let backoff: [TimeInterval] = [3 * 60, 6 * 60, 12 * 60, 24 * 60, maximumBackoff]

  private struct Check {
    var due: Date
    var failures = 0
    var failure: DashboardSource.Failure?
  }
  private var checks: [DashboardSource.Scope: Check] = [:]
  private var lastInventory: (date: Date, interval: TimeInterval)?
  typealias Scope = DashboardSource.Scope

  /// Only a display or resume event can bring a stale reading forward. Receiving the same
  /// cached measurement must never trigger another immediate read.
  mutating func refreshStale(in footer: DashboardFooter?, scope: Scope, now: Date) {
    for group in footer?.groups ?? [] {
      for entry in group.entries where scope.contains(.entry(entry.id)) && !entry.failed {
        let freshness = entry.freshness(at: now)
        if freshness == .stale || freshness == .expired {
          let target = Scope.entry(entry.id)
          if let check = checks[target], check.due > now, check.failures == 0 {
            checks[target]?.due = now
          }
        }
      }
    }
  }

  /// Request the new login promptly without clearing a provider deadline or sibling backoff.
  mutating func invalidate(_ profile: DashboardProfile, evidence: DashboardProfile.Evidence) {
    let provider = profile.backend.rawValue
    let target: Scope
    if case .verified(let account) = evidence {
      target = .entry(.init(provider: provider, account: account))
    } else {
      target = .provider(provider)
    }
    checks[target, default: Check(due: .distantPast)].due = .distantPast
  }

  /// A broad request must respect every cooldown it would touch, even on explicit refresh.
  func cooldown(_ scope: Scope) -> Date? {
    checks.compactMap { target, check in
      scope.contains(target) || target.contains(scope) ? check.failure?.retryAfter : nil
    }.max()
  }

  func reason(for id: DashboardFooter.Entry.ID) -> DashboardSource.Failure.Reason {
    if let provider = checks[.provider(id.provider)]?.failure, provider.reason != .unknown {
      return provider.reason
    }
    return checks[.entry(id)]?.failure?.reason ?? .unknown
  }

  var recovery: String? {
    let reasons = checks.values.compactMap { $0.failure?.reason }
    return (reasons.first { $0 != .unknown } ?? reasons.first)?.guidance
  }

  func next(filtering: DashboardSource.Filtering, now: Date) -> (scope: Scope, date: Date) {
    guard let lastInventory else { return (.all, now) }
    let inventoryDue = lastInventory.date.addingTimeInterval(lastInventory.interval)
    // Staggered retries can keep pushing the latest local deadline forward. Bound that delay
    // from the last full read, but always respect a longer provider cooldown.
    let retry = checks.values.filter { $0.failures > 0 }.map(\.due).max() ?? .distantPast
    let limit = lastInventory.date.addingTimeInterval(Self.maximumBackoff)
    let deadline = cooldown(.all) ?? .distantPast
    let inventory = max(inventoryDue, min(retry, limit), deadline)
    if inventory <= now { return (.all, now) }
    var next = (scope: Scope.all, date: inventory)
    for (target, check) in checks {
      let scope = filtering.scope(for: target)
      let date = max(check.due, cooldown(scope) ?? .distantPast)
      if date < next.date { next = (scope, date) }
    }
    return next
  }

  mutating func record(
    _ request: DashboardSource.Request, result: CodexBarDashboard?, footer: DashboardFooter?,
    source: DashboardSource, at now: Date
  ) {
    if request.scope == .all { lastInventory = (now, request.mode.interval) }
    var targets: [DashboardSource.Scope: Bool] = [:]
    var resets: [Scope: Date] = [:]
    for group in footer?.groups ?? [] {
      for entry in group.entries where request.scope.contains(.entry(entry.id)) {
        targets[.entry(entry.id)] = entry.failed
        resets[.entry(entry.id)] = entry.windows.compactMap(\.reset).filter { $0 > now }.min()
      }
    }
    for provider in result?.providers ?? []
    where provider.enabled && request.scope.contains(.provider(provider.id)) {
      let missing = footer?.groups.contains { $0.id == provider.id } != true
      let failed = provider.error != nil || provider.accountsError != nil
      if case .partial = provider.inventory {
        targets[.provider(provider.id)] = true
      } else if missing || failed {
        targets[.provider(provider.id)] = failed || provider.accounts == nil
      }
    }
    if targets.isEmpty || result?.hasMalformedProviders == true {
      targets[request.scope] = result == nil || footer?.partial == true
    }
    checks = checks.filter { !request.scope.contains($0.key) || targets[$0.key] != nil }
    for (target, failed) in targets {
      var check = checks[target] ?? Check(due: now)
      if failed {
        let requested =
          request.manual && (request.entry == nil || request.entry.map(Scope.entry) == target)
        var failure = source.failure(target)
        if !requested, check.failures > 0, check.due > now {
          if let deadline = failure.retryAfter,
            deadline > (check.failure?.retryAfter ?? .distantPast)
          {
            check.failure?.retryAfter = deadline
            check.due = max(check.due, deadline)
            checks[target] = check
          }
          continue
        }
        if failure.reason == .unknown,
          let provider = result?.providers.first(where: { Scope.provider($0.id).contains(target) })
        {
          failure.reason = .providerError(provider.error?.kind)
        }
        check.failure = failure
        let local = now.addingTimeInterval(Self.backoff[check.failures])
        check.due = max(local, check.failure?.retryAfter ?? .distantPast)
        check.failures = min(check.failures + 1, Self.backoff.count - 1)
      } else {
        let regular = now.addingTimeInterval(request.mode.interval)
        check = Check(due: min(regular, resets[target] ?? regular))
      }
      checks[target] = check
    }
  }
}
