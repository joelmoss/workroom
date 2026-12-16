import Foundation

/// The quota fields of a full `codexbar dashboard --no-cost` snapshot. Keep provider summaries
/// separate from account rows: the default login can be distinct from every managed account.
/// Contract: https://github.com/steipete/CodexBar/blob/v0.87.0/docs/dashboard-api.md
struct CodexBarDashboard: Decodable, Sendable {
  let generatedAt: Date
  let staleAfterSeconds: Int
  let host: Host
  let providers: [Provider]

  struct Host: Decodable, Sendable {
    let codexBarVersion: String?
    let refreshIntervalSeconds: Int
    let usageBarsShowUsed: Bool?
  }

  struct Provider: Decodable, Sendable {
    let id: String
    let name: String
    let enabled: Bool
    let source: String
    let display: Display
    let identity: Identity?
    let windows: [Window]
    /// Can reflect a service status change or an error, not necessarily a usage measurement.
    let updatedAt: Date?
    let error: ProviderError?
    let warnings: [String]?
    /// A missing inventory isn't the same as a successful empty list.
    let accounts: [Account]?
    let accountsError: String?
  }

  struct Display: Decodable, Sendable {
    let sortKey: Int
  }

  struct ProviderError: Decodable, Sendable {
    let code: Int32
    let kind: String?
    let message: String
  }

  struct Account: Decodable, Sendable {
    /// Opaque and scoped to its provider. Neither the label nor `active` identifies a pane.
    let id: String
    let label: String
    let active: Bool
    let identity: Identity?
    let windows: [Window]
    let pace: Pace?
    let updatedAt: Date?
    let error: String?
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
    let label: String
    let usedPercent: Double?
    let remainingPercent: Double?
    let resetAt: Date?
    let idle: Bool?
  }

  enum Failure: Error, Equatable {
    case unsupportedSchema(Int)
  }

  private enum CodingKeys: CodingKey {
    case schemaVersion, generatedAt, staleAfterSeconds, host, providers
  }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    let version = try fields.decode(Int.self, forKey: .schemaVersion)
    guard version == 1 else { throw Failure.unsupportedSchema(version) }
    generatedAt = try fields.decode(Date.self, forKey: .generatedAt)
    staleAfterSeconds = try fields.decode(Int.self, forKey: .staleAfterSeconds)
    host = try fields.decode(Host.self, forKey: .host)
    providers = try fields.decode([Provider].self, forKey: .providers)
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
