import Darwin
import Defaults
import Foundation
import WorkroomDomain
import WorkroomSystem

/// The same profile can run in any project and in Quick Terminal. An empty report means the
/// variable was unset. Keep that key distinct from an explicit path even to the same directory.
struct DashboardProfile: Codable, Hashable, Sendable {
  enum Host: String, Codable, Sendable { case local }

  let host: Host
  let backend: CodingAgent
  let directory: String

  init?(local backend: CodingAgent, directory: String) {
    guard directory.isEmpty || directory.hasPrefix("/") else { return nil }
    host = .local
    self.backend = backend
    self.directory = directory
  }

  init?(
    backend: CodingAgent, claudeProfile: PaneClaudeProfile?, codexHome: String? = nil, remote: Bool
  ) {
    guard !remote else { return nil }
    let path: String
    switch backend {
    case .claude:
      guard case .reported(let directory) = claudeProfile else { return nil }
      path = directory
    case .codex:
      guard let codexHome else { return nil }
      path = codexHome
    case .pi, .omp:
      return nil
    }
    self.init(local: backend, directory: path)
  }
}

extension CodexBarDashboard {
  /// Establish eligibility before the footer drops duplicate rows. Dashboard v1's Claude
  /// adapter identifies a reusable cswap slot. A managed UUID identifies a saved entry only.
  var linkableIDs: Set<DashboardFooter.Entry.ID> {
    var ids: Set<DashboardFooter.Entry.ID> = []
    let providersByID = Dictionary(grouping: providers, by: \.id)
    for (provider, rows) in providersByID where rows.count == 1 {
      guard let row = rows.first, row.enabled, let accounts = row.accounts else { continue }
      let entries = Dictionary(grouping: accounts, by: \.id)
      for (id, matches) in entries where matches.count == 1 {
        let entry = DashboardFooter.Entry.ID(provider: provider, account: id)
        if entry.isManagedCodex { ids.insert(entry) }
        #if DEBUG
          if ["claude", "codex"].contains(provider), ["fixture:blue", "fixture:green"].contains(id)
          {
            ids.insert(entry)
          }
        #endif
      }
    }
    return ids
  }
}

extension DashboardFooter {
  func choices(for profile: DashboardProfile) -> [Entry] {
    let group = groups.first { $0.id == profile.backend.rawValue }
    return group?.entries.filter {
      guard linkableIDs.contains($0.id), !$0.invalidatedProfiles.contains(profile) else {
        return false
      }
      switch profileEvidence[profile] {
      case .missing: return false
      case .verified(let account): return $0.id.account == account
      case .unknown, nil: return true
      }
    } ?? []
  }

  mutating func invalidateReadings(for profile: DashboardProfile) {
    guard let group = groups.firstIndex(where: { $0.id == profile.backend.rawValue }) else {
      return
    }
    for row in groups[group].entries.indices {
      groups[group].entries[row].invalidatedProfiles.insert(profile)
    }
  }
}

extension DashboardProfile {
  /// Only an authoritative reference to a stable provider entry qualifies. The dashboard's
  /// active flag, email and reusable slot are never evidence of the login in this directory.
  enum Evidence: Equatable, Sendable {
    case unknown, missing
    case verified(String)
  }
}

struct DashboardPaneReadings: Sendable {
  private(set) var footer: DashboardFooter?
  private(set) var generation = UUID()
  private var evidence: [DashboardProfile: DashboardProfile.Evidence] = [:]

  mutating func observe(
    _ identity: DashboardProfile.Evidence, for profile: DashboardProfile,
    links: inout DashboardPaneLinks
  ) {
    guard (evidence[profile] ?? .unknown) != identity else { return }
    generation = UUID()
    evidence[profile] = identity
    links.reassess(profile, evidence: identity)
    footer?.profileEvidence = evidence
    footer?.invalidateReadings(for: profile)
  }

  mutating func accept(_ snapshot: DashboardFooter, startedAt: UUID) {
    guard startedAt == generation else { return }
    var snapshot = snapshot
    snapshot.profileEvidence = evidence
    footer = snapshot
  }
}

struct DashboardPaneLinks: Codable, Equatable, Sendable, Defaults.Serializable {
  /// A path can be reused between checks. A replacement needs an explicit new link even if
  /// the dashboard still has a verified reading from the previous occupant.
  private enum Directory: Codable, Equatable, Sendable {
    case present(device: dev_t, inode: ino_t, created: time_t, nanoseconds: Int)
    case missing, replaced
    indirect case absent(previous: Directory)

    var isMissing: Bool {
      switch self {
      case .missing, .absent: true
      case .present, .replaced: false
      }
    }

    func observing(_ current: Directory) -> Directory {
      if current == .missing { return isMissing ? self : .absent(previous: self) }
      if case .absent(let previous) = self { return previous == current ? current : .replaced }
      return self == current ? current : .replaced
    }

    static func inspect(_ path: String) -> Directory? {
      var info = stat()
      guard fstatat(AT_FDCWD, path, &info, 0) == 0 else {
        // Permission failures and transient I/O errors say nothing about disappearance.
        return errno == ENOENT || errno == ENOTDIR ? .missing : nil
      }
      guard info.st_mode & S_IFMT == S_IFDIR else { return .missing }
      return .present(
        device: info.st_dev, inode: info.st_ino, created: info.st_birthtimespec.tv_sec,
        nanoseconds: info.st_birthtimespec.tv_nsec)
    }
  }

  /// The login a Codex folder held when it was linked, and the one it held at the last check.
  private struct Login: Codable, Equatable, Sendable {
    var linked: CodexLogin?
    var current: CodexLogin

    var changed: Bool {
      guard let linked, linked != .noFile else { return false }
      return linked.account != current.account
    }

    /// The first known login after linking is the one the user chose the account for.
    mutating func observe(_ login: CodexLogin) {
      current = login
      if linked == nil || linked == .noFile { linked = login }
    }
  }

  private var logins: [DashboardProfile: Login] = [:]
  /// The pane a link was made from. Its Codex can predate the link, so its login wasn't read.
  private var linkedFrom: [DashboardProfile: UUID] = [:]
  private var directories: [DashboardProfile: Directory] = [:]
  private var accounts: [DashboardProfile: String] = [:]
  private var ignored: Set<DashboardProfile> = []
  private var requiresVerification: Set<DashboardProfile> = []

  init() {}

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    accounts = try fields.decode([DashboardProfile: String].self, forKey: .accounts)
    directories =
      try fields.decodeIfPresent([DashboardProfile: Directory].self, forKey: .directories) ?? [:]
    logins = try fields.decodeIfPresent([DashboardProfile: Login].self, forKey: .logins) ?? [:]
    linkedFrom =
      try fields.decodeIfPresent([DashboardProfile: UUID].self, forKey: .linkedFrom) ?? [:]
    ignored = try fields.decodeIfPresent(Set<DashboardProfile>.self, forKey: .ignored) ?? []
    requiresVerification =
      try fields.decodeIfPresent(Set<DashboardProfile>.self, forKey: .requiresVerification) ?? []
  }

  var profiles: Set<DashboardProfile> { ignored.union(accounts.keys) }

  func checkingDirectories(home: URL) async throws -> Self {
    try await runBlocking(qos: .utility) {
      var checked = self
      for profile in accounts.keys {
        guard let (path, directory) = inspect(profile, home: home) else { continue }
        checked.directories[profile] = directory
        if let login = login(for: profile, at: path, directory) {
          checked.logins[profile, default: Login(current: login)].observe(login)
        }
      }
      return checked
    }
  }

  /// The login a linked Codex folder holds now, or nil if the folder isn't the one linked.
  func codexLogin(for profile: DashboardProfile, home: URL) async throws -> CodexLogin? {
    guard hasManualLink(profile) else { return nil }
    return try await runBlocking(qos: .utility) {
      guard let (path, directory) = inspect(profile, home: home) else { return nil }
      return login(for: profile, at: path, directory)
    }
  }

  private func inspect(_ profile: DashboardProfile, home: URL) -> (String, Directory)? {
    // Resolve an unset variable only for this check. Neither the saved key nor the pane changes.
    var path = profile.directory
    if path.isEmpty {
      path = home.appendingPathComponent(".\(profile.backend.rawValue)", isDirectory: true).path
    }
    guard profile.host == .local, path.hasPrefix("/"), !path.utf8.contains(0),
      let current = Directory.inspect(path)
    else { return nil }
    return (path, directories[profile]?.observing(current) ?? current)
  }

  /// A folder that replaced the linked one was never linked itself, so don't read its login.
  private func login(
    for profile: DashboardProfile, at path: String, _ directory: Directory
  ) -> CodexLogin? {
    guard profile.backend == .codex, case .present = directory else { return nil }
    return CodexLogin.read(folder: path)
  }

  func directoryReplaced(_ profile: DashboardProfile) -> Bool {
    directories[profile] == .replaced
  }

  func canAdd(
    _ profile: DashboardProfile, moving: DashboardProfile?, in footer: DashboardFooter?
  ) -> Bool {
    if profile == moving { return directoryReplaced(profile) }
    return !profiles.contains(profile) && footer?.profileEvidence[profile] == nil
  }

  func hasManualLink(_ profile: DashboardProfile) -> Bool { accounts[profile] != nil }

  func isIgnored(_ profile: DashboardProfile) -> Bool { ignored.contains(profile) }

  mutating func ignore(_ profile: DashboardProfile) { ignored.insert(profile) }
  mutating func undoIgnore(_ profile: DashboardProfile) { ignored.remove(profile) }

  mutating func remove(_ profile: DashboardProfile) {
    accounts[profile] = nil
    directories[profile] = nil
    logins[profile] = nil
    linkedFrom[profile] = nil
    requiresVerification.remove(profile)
    undoIgnore(profile)
  }

  mutating func reassess(_ profile: DashboardProfile, evidence: DashboardProfile.Evidence) {
    guard let account = accounts[profile] else { return }
    switch evidence {
    case .unknown: return
    case .verified(let id) where id == account: requiresVerification.remove(profile)
    case .verified, .missing: requiresVerification.insert(profile)
    }
  }

  struct Meter {
    let group: DashboardFooter.Group
    let entry: DashboardFooter.Entry
  }

  mutating func link(
    _ profile: DashboardProfile, to id: DashboardFooter.Entry.ID, in footer: DashboardFooter,
    moving: DashboardProfile? = nil, from pane: UUID? = nil
  ) {
    if let moving, !canAdd(profile, moving: moving, in: footer) { return }
    guard directories[profile]?.isMissing != true,
      footer.choices(for: profile).contains(where: { $0.id == id }), let account = id.account
    else { return }
    accounts[profile] = account
    logins[profile]?.linked = nil
    linkedFrom[profile] = pane
    if directoryReplaced(profile) {
      directories[profile] = nil
      // Sessions of the folder that was here before must not match while this one is unread.
      if profile.backend == .codex { logins[profile] = Login(current: .noFile) }
    }
    requiresVerification.remove(profile)
    undoIgnore(profile)
    if let moving, moving != profile { remove(moving) }
  }

  enum Status: Equatable {
    case ignored, missing, conflict, loginChanged, unavailable, unlinked
    case manual(String)
    case automatic(String)
  }

  func status(for profile: DashboardProfile, in footer: DashboardFooter?) -> Status {
    resolve(profile, in: footer).status
  }

  func meter(for profile: DashboardProfile, in footer: DashboardFooter) -> Meter? {
    resolve(profile, in: footer).meter
  }

  /// The meter for one running command. Two sessions can share a folder and use different
  /// logins, so a sign-in hides the meters of sessions that started before it.
  func meter(
    for profile: DashboardProfile, running run: CodexRun, in footer: DashboardFooter
  ) -> Meter? {
    matches(profile, run) ? meter(for: profile, in: footer) : nil
  }

  /// Whether a pane can choose the account for its folder. After a new sign-in, only a session
  /// using it can.
  func canLink(_ profile: DashboardProfile, running run: CodexRun, in footer: DashboardFooter)
    -> Bool
  {
    switch status(for: profile, in: footer) {
    case .unlinked: true
    case .loginChanged: run.login != nil && matches(profile, run)
    default: false
    }
  }

  private func matches(_ profile: DashboardProfile, _ run: CodexRun) -> Bool {
    // Nothing read for this folder: another agent, or a login file that can't be read.
    guard let login = logins[profile] else { return true }
    if let started = run.login { return started == login.current }
    return linkedFrom[profile] == run.pane && (login.linked ?? login.current) == login.current
  }

  private func resolve(_ profile: DashboardProfile, in footer: DashboardFooter?)
    -> (status: Status, meter: Meter?)
  {
    if isIgnored(profile) { return (.ignored, nil) }
    let evidence = footer?.profileEvidence[profile] ?? .unknown
    if directories[profile]?.isMissing == true || evidence == .missing { return (.missing, nil) }
    if directoryReplaced(profile) { return (.conflict, nil) }
    let account: String
    if let manual = accounts[profile] {
      if logins[profile]?.changed == true { return (.loginChanged, nil) }
      if case .verified(let id) = evidence, id != manual { return (.conflict, nil) }
      if requiresVerification.contains(profile), evidence != .verified(manual) {
        return (.conflict, nil)
      }
      account = manual
    } else if case .verified(let verified) = evidence {
      account = verified
    } else {
      return (.unlinked, nil)
    }
    guard let footer, let group = footer.groups.first(where: { $0.id == profile.backend.rawValue }),
      let entry = footer.choices(for: profile).first(where: { $0.id.account == account })
    else { return (.unavailable, nil) }
    let status: Status = accounts[profile] == nil ? .automatic(entry.label) : .manual(entry.label)
    return (status, Meter(group: group, entry: entry))
  }
}
