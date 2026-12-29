import Foundation
import WorkroomSystem

/// The quota fields of a full `codexbar dashboard --no-cost` snapshot. Keep provider summaries
/// separate from account rows: the default login can be distinct from every managed account.
/// Contract: https://github.com/steipete/CodexBar/blob/v0.87.0/docs/dashboard-api.md
struct CodexBarDashboard: Decodable, Sendable {
  let generatedAt: Date
  private(set) var expandedAccounts = false
  let host: Host
  let providers: [Provider]
  let hasMalformedProviders: Bool

  /// Redacted output numbers every account, which hides claude-swap aliases and leaves a reused
  /// slot looking like the login it replaced. The snapshot therefore holds emails and raw error
  /// text. `DashboardFooter` is the boundary: neither may pass it.
  private static let arguments = ["dashboard", "--no-cost", "--identity", "full"]

  /// Explicit development read only. Even with costs disabled this can prompt for credentials.
  static func readOnce(executable: URL) async -> (snapshot: Self?, version: SemanticVersion)? {
    guard let minimum = SemanticVersion("0.87.0"),
      case .found(let installation) = await CodexBarInstallation.discover(
        minimum: minimum, selected: executable, running: [], installed: []),
      !Task.isCancelled
    else { return nil }
    let result = await StatusCommandRunner().run(
      installation.executable.path, arguments,
      in: FileManager.default.homeDirectoryForCurrentUser.path, timeout: 30)
    guard !Task.isCancelled, result.ok, !result.stdoutTruncated else {
      return (nil, installation.version)
    }
    return (try? decode(Data(result.stdout.utf8)), installation.version)
  }

  /// Remembers per executable build whether `dashboard` accepts `--all-accounts`. Released
  /// 0.87.0 does not; later builds list it in `dashboard --help`. Never caches a failed probe.
  actor Capabilities {
    private var probed: [String: Bool] = [:]

    func allAccounts(
      _ installation: CodexBarInstallation, runner: some StatusCommandRunning, home: String
    ) async -> Bool {
      let key = installation.executable.path + "\0" + installation.version.dashboardDisplayVersion
      if let known = probed[key] { return known }
      let result = await runner.run(
        installation.executable.path, ["dashboard", "--help"], in: home, timeout: 5)
      guard result.ok, !result.stdoutTruncated else { return false }
      let supported = result.stdout.split(whereSeparator: \.isWhitespace)
        .contains { $0.hasPrefix("[--all-accounts") || $0 == "--all-accounts" }
      probed[key] = supported
      return supported
    }
  }

  static let sharedCapabilities = Capabilities()

  /// One background snapshot from a selected installation. Returns nil on any failure of the
  /// whole run; per-account failures (expired or missing auth) stay as row errors.
  static func collect(
    installation: CodexBarInstallation,
    runner: some StatusCommandRunning = StatusCommandRunner(maxBytes: 4 * 1024 * 1024),
    capabilities: Capabilities = sharedCapabilities,
    home: String = FileManager.default.homeDirectoryForCurrentUser.path
  ) async -> Self? {
    guard !Task.isCancelled else { return nil }
    var args = arguments
    let expanded = await capabilities.allAccounts(installation, runner: runner, home: home)
    if expanded { args.append("--all-accounts") }
    guard !Task.isCancelled else { return nil }
    let result = await runner.run(installation.executable.path, args, in: home, timeout: 30)
    guard !Task.isCancelled, result.ok, !result.stdoutTruncated else { return nil }
    guard var snapshot = try? decode(Data(result.stdout.utf8)) else { return nil }
    snapshot.expandedAccounts = expanded
    return snapshot
  }

  /// Whether an account missing from this provider's list has been removed from CodexBar. Only
  /// `--all-accounts` output qualifies: it reports missing accounts in `accountsError` and lists
  /// failed ones. It omits the list when no account is left, which looks the same as a failure.
  /// https://github.com/steipete/CodexBar/blob/v0.88.3/docs/dashboard-api.md
  func listsEveryAccount(_ provider: Provider) -> Bool {
    guard expandedAccounts, provider.enabled, case .reported(let rows) = provider.inventory,
      !rows.isEmpty
    else { return false }
    let ids = Set(rows.map(\.id))
    return ids.count == rows.count && !ids.contains("")
  }

  /// Decode each element in its own decoder so a failure consumes exactly that row. Keep the
  /// distinction between a rejected row and an empty array, especially for account inventories.
  private struct Row<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
      value = try? Value(from: decoder)
    }
  }

  struct Host: Decodable, Sendable {
    let codexBarVersion: String?
    let refreshIntervalSeconds: Int?
    let usageBarsShowUsed: Bool?

    private enum CodingKeys: CodingKey {
      case codexBarVersion, refreshIntervalSeconds, usageBarsShowUsed
    }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      codexBarVersion = try? fields.decode(String.self, forKey: .codexBarVersion)
      refreshIntervalSeconds = try? fields.decode(Int.self, forKey: .refreshIntervalSeconds)
      usageBarsShowUsed = try? fields.decode(Bool.self, forKey: .usageBarsShowUsed)
    }
  }

  struct Provider: Decodable, Sendable {
    let id: String
    let name: String
    let enabled: Bool
    let source: String?
    let display: Display?
    let identity: Identity?
    let windows: [Window]
    /// Can reflect a service status change or an error, not necessarily a usage measurement.
    let updatedAt: Date?
    let error: ProviderError?
    let warnings: [String]?
    /// A list alone cannot establish removal, not even `.reported([])`: see `listsEveryAccount`.
    /// Keep the readable rows of a partial list without treating it as a replacement.
    enum Inventory: Sendable {
      case unavailable
      case partial([Account])
      case reported([Account])
    }

    let inventory: Inventory
    let accountsError: String?

    var accounts: [Account]? {
      switch inventory {
      case .unavailable: nil
      case .partial(let rows): rows.isEmpty ? nil : rows
      case .reported(let rows): rows
      }
    }

    private enum CodingKeys: CodingKey {
      case id, name, enabled, source, display, identity, windows, updatedAt, error, warnings
      case accounts, accountsError
    }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      id = try fields.decode(String.self, forKey: .id)
      name = try fields.decode(String.self, forKey: .name)
      enabled = try fields.decode(Bool.self, forKey: .enabled)
      source = try? fields.decode(String.self, forKey: .source)
      display = try? fields.decode(Display.self, forKey: .display)
      identity = try? fields.decode(Identity.self, forKey: .identity)
      windows = Window.read(from: fields, forKey: .windows)
      updatedAt = try? fields.decode(Date.self, forKey: .updatedAt)
      error = try fields.decodeIfPresent(ProviderError.self, forKey: .error)
      warnings = try? fields.decode([String].self, forKey: .warnings)

      let diagnostic = try fields.decodeIfPresent(Row<String>.self, forKey: .accountsError)
      accountsError = diagnostic?.value
      do {
        guard let rows = try fields.decodeIfPresent([Row<Account>].self, forKey: .accounts) else {
          inventory = .unavailable
          return
        }
        let valid = rows.compactMap(\.value)
        let partial = diagnostic != nil || valid.count != rows.count
        inventory = partial ? .partial(valid) : .reported(valid)
      } catch {
        inventory = .partial([])
      }
    }
  }

  struct Display: Decodable, Sendable {
    let sortKey: Int?
  }

  struct ProviderError: Decodable, Sendable {
    let code: Int32?
    let kind: String?
    let message: String?

    private enum CodingKeys: CodingKey { case code, kind, message }

    init(from decoder: Decoder) {
      let fields = try? decoder.container(keyedBy: CodingKeys.self)
      code = try? fields?.decode(Int32.self, forKey: .code)
      kind = try? fields?.decode(String.self, forKey: .kind)
      message = try? fields?.decode(String.self, forKey: .message)
    }
  }

  struct Account: Decodable, Sendable {
    /// Opaque and scoped to its provider. Neither the label nor `active` identifies a pane.
    let id: String
    let label: String?
    let active: Bool
    let identity: Identity?
    let windows: [Window]
    let pace: Pace?
    let updatedAt: Date?
    let error: String?

    private enum CodingKeys: CodingKey {
      case id, label, active, identity, windows, pace, updatedAt, error
    }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      id = try fields.decode(String.self, forKey: .id)
      active = try fields.decode(Bool.self, forKey: .active)
      label = try? fields.decode(String.self, forKey: .label)
      identity = try? fields.decode(Identity.self, forKey: .identity)
      windows = Window.read(from: fields, forKey: .windows)
      pace = try? fields.decode(Pace.self, forKey: .pace)
      updatedAt = try? fields.decode(Date.self, forKey: .updatedAt)
      error = try? fields.decode(String.self, forKey: .error)
    }
  }

  struct Pace: Decodable, Sendable {
    struct Estimate: Decodable, Sendable {
      let summary: String
    }

    let primary: Estimate?
    let secondary: Estimate?
    let tertiary: Estimate?
  }

  struct Identity: Decodable, Sendable {
    let accountEmail: String?
    let plan: String?
  }

  struct Window: Decodable, Sendable {
    let kind: String
    let label: String?
    let usedPercent: Double?
    let remainingPercent: Double?
    let resetAt: Date?
    let idle: Bool?

    private enum CodingKeys: CodingKey {
      case kind, label, usedPercent, remainingPercent, resetAt, idle
    }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      kind = try fields.decode(String.self, forKey: .kind)
      label = try? fields.decode(String.self, forKey: .label)
      usedPercent = try fields.decodeIfPresent(Double.self, forKey: .usedPercent)
      remainingPercent = try fields.decodeIfPresent(Double.self, forKey: .remainingPercent)
      resetAt = try? fields.decode(Date.self, forKey: .resetAt)
      idle = try? fields.decode(Bool.self, forKey: .idle)
    }

    /// A failed fetch can have an error and no windows. Never invent a zero reading.
    static func read<Key>(from fields: KeyedDecodingContainer<Key>, forKey key: Key) -> [Window] {
      let rows = try? fields.decode([Row<Window>].self, forKey: key)
      return rows?.compactMap(\.value) ?? []
    }
  }

  enum Failure: Error, Equatable {
    case unsupportedSchema(Int)
  }

  private enum CodingKeys: CodingKey {
    case schemaVersion, generatedAt, host, providers
  }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    let version = try fields.decode(Int.self, forKey: .schemaVersion)
    guard version == 1 else { throw Failure.unsupportedSchema(version) }
    generatedAt = try fields.decode(Date.self, forKey: .generatedAt)
    host = try fields.decode(Host.self, forKey: .host)
    let rows = try fields.decode([Row<Provider>].self, forKey: .providers)
    providers = rows.compactMap(\.value)
    hasMalformedProviders = providers.count != rows.count
  }

  static func decode(_ data: Data) throws -> Self {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let value = try decoder.singleValueContainer()
      let string = try value.decode(String.self)
      guard let date = CodingAgentUsageDecoding.parseISO8601(string) else {
        throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected ISO 8601")
      }
      return date
    }
    return try decoder.decode(Self.self, from: data)
  }
}
