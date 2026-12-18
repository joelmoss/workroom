import Foundation
import WorkroomDomain

/// The same profile can run in any project and in Quick Terminal. An empty report means the
/// variable was unset. Never expand it to a path or resolve a relative path against Workroom's cwd.
struct DashboardProfile: Codable, Hashable, Sendable {
  enum Host: String, Codable, Sendable { case local }

  let host: Host
  let backend: CodingAgent
  let directory: String

  init?(backend: CodingAgent, claudeProfile: PaneClaudeProfile?, remote: Bool) {
    guard !remote, backend == .claude, case .reported(let path) = claudeProfile,
      path.isEmpty || path.hasPrefix("/")
    else { return nil }
    host = .local
    self.backend = backend
    directory = path
  }
}

extension CodexBarDashboard {
  /// Establish eligibility before the footer drops duplicate rows. Dashboard v1's Claude
  /// adapter identifies a reusable cswap slot. Only the synthetic CLI promises stable IDs.
  var linkableIDs: Set<DashboardFooter.Entry.ID> {
    var ids: Set<DashboardFooter.Entry.ID> = []
    #if DEBUG
      let providersByID = Dictionary(grouping: providers, by: \.id)
      for (provider, rows) in providersByID where rows.count == 1 {
        guard let row = rows.first, row.enabled, let accounts = row.accounts else { continue }
        let entries = Dictionary(grouping: accounts, by: \.id)
        for (id, matches) in entries where matches.count == 1 {
          if provider == "claude", ["fixture:blue", "fixture:green"].contains(id) {
            ids.insert(.init(provider: provider, account: id))
          }
        }
      }
    #endif
    return ids
  }
}

extension DashboardFooter {
  func choices(for profile: DashboardProfile) -> [Entry] {
    let group = groups.first { $0.id == profile.backend.rawValue }
    return group?.entries.filter { linkableIDs.contains($0.id) } ?? []
  }
}

struct DashboardPaneLinks: Codable, Equatable, Sendable {
  private var accounts: [DashboardProfile: String] = [:]

  struct Meter {
    let group: DashboardFooter.Group
    let entry: DashboardFooter.Entry
  }

  mutating func link(
    _ profile: DashboardProfile, to id: DashboardFooter.Entry.ID, in footer: DashboardFooter
  ) {
    guard footer.choices(for: profile).contains(where: { $0.id == id }), let account = id.account
    else { return }
    accounts[profile] = account
  }

  func meter(for profile: DashboardProfile, in footer: DashboardFooter) -> Meter? {
    guard let account = accounts[profile],
      let group = footer.groups.first(where: { $0.id == profile.backend.rawValue }),
      let entry = group.entries.first(where: { $0.id.account == account }),
      footer.linkableIDs.contains(entry.id)
    else { return nil }
    return Meter(group: group, entry: entry)
  }
}
