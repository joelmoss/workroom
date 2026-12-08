import Defaults
import Foundation
import HostDrivers
import Observation
import WorkroomDomain
import WorkroomSystem
import os

/// Whether this Mac wants Workroom's hooks for Claude Code and Codex (`agentHooks`): the Agents tab
/// offers them while it is `notOffered`; dismissing the offer makes it `dismissed`; installing
/// makes it `installed`. Removing them, or turning Agents off, makes it `notOffered` again, so the
/// offer comes back.
enum AgentHooksChoice: String, CaseIterable, Defaults.Serializable,
  Defaults.PreferRawRepresentable
{
  case notOffered
  case dismissed
  case installed
}

/// What a step of `AgentHooksInstaller` asks the CLI.
enum AgentHooksRequest: Equatable, Sendable {
  case install
  /// This app's want of them goes; they are uninstalled once no other app wants them.
  case removeOwn
  /// Settings ▸ Labs ▸ Remove: uninstalled whoever wants them.
  case removeAll
  case status

  /// `workroom agent-hooks`'s arguments for it, for `owner` (this app's bundle id).
  func arguments(owner: String) -> [String] {
    switch self {
    case .install: ["install", "--owner", owner]
    case .removeOwn: ["remove", "--owner", owner]
    case .removeAll: ["remove", "--all"]
    case .status: ["status"]
    }
  }

  var isRemoval: Bool { self == .removeOwn || self == .removeAll }
}

/// Workroom's hooks for Claude Code and Codex (#768, #769, ADR 0084), behind Settings ▸ Labs ▸
/// Agents (`AgentsLab`): the Agents tab's offer, Labs' install state, Install and Remove, and what
/// each host connect does with them. The bundled CLI's `workroom agent-hooks` alone decides what
/// is Workroom's in each program's config; this decides when to ask it, for this app's owner
/// (`owner(forBundleID:)`: its bundle id, one for every Dev build), so a stable, a Nightly and a
/// Dev app each keep their own want of the one shared plugin.
///
/// The state, by construction. One choice (`agentHooks`); per target, persisted, whether this
/// app's want may be recorded there (`agentHooksOnMac`, `agentHooksHosts`), marked as an install
/// is about to start and unmarked once a removal there went through (one that kept a profile it
/// couldn't reach didn't), each write under one lock (`marks`); and where a Remove
/// everywhere hasn't gone through yet (`agentHooksRemoveEverywhere`, this Mac as `.local`). Each
/// target reconciles by one rule: a pending Remove everywhere runs `remove --all`; Agents on with
/// the hooks installed runs `install`; otherwise `remove --owner`, which does nothing where
/// nothing was installed. This Mac reconciles at launch and at each change of the switch; each
/// host at its connect, and the hosts connected now at each Install, Remove and switch-off.
@MainActor
@Observable
final class AgentHooksInstaller {
  static let shared = AgentHooksInstaller()

  /// Runs `workroom agent-hooks <arguments> --json` in a home folder, with the only
  /// `CLAUDE_CONFIG_DIR` and `CODEX_HOME` it is to see.
  typealias Runner =
    @Sendable (_ arguments: [String], _ home: String, _ variables: [String: String]) async throws
    -> AgentHooksReport

  /// What a connect does with the hooks on a host.
  struct HostPlan: Equatable, Sendable {
    let policy: DaemonBootstrap.WorkroomSkillPolicy
    let owner: DaemonBootstrap.AgentHooksOwner

    static let leave = HostPlan(policy: .leave, owner: .everyone)
  }

  /// How this reaches the hosts: those connected now, those config records, one host's sync, and
  /// the name Labs gives a host. `enabled` false leaves every host alone: a test process, whose
  /// hosts are real ones.
  struct Hosts: Sendable {
    var enabled: Bool
    var connected: @Sendable () async -> [HostID]
    var recorded: @Sendable () -> [HostID]
    var sync:
      @Sendable (HostID, DaemonBootstrap.WorkroomSkillPolicy, DaemonBootstrap.AgentHooksOwner)
        async -> DaemonBootstrap.Outcome.WorkroomSkill?
    /// The host as the person knows it, or nil for one no window names.
    var name: @MainActor @Sendable (HostID) -> String? = { _ in nil }

    static let none = Hosts(
      enabled: false, connected: { [] }, recorded: { [] }, sync: { _, _, _ in nil })

    /// What Labs calls `host`: an SSH host by its destination, any other by its workroom (or its
    /// project, for a project's base), as the sidebar names them; nil when no window has it. A
    /// container's machine name is a UUID, which says nothing to the person.
    @MainActor static func shownName(of host: HostID) -> String? {
      guard case .remote(let id) = host else { return nil }
      let shown = { (descriptor: HostDescriptor, owner: String) -> String in
        if descriptor.kind == .ssh, let destination = descriptor.sshDestination {
          return destination
        }
        return "\(owner)'s host"
      }
      for store in WindowRegistry.shared.allStores {
        for project in store.projectStore.projects {
          if let base = project.host, base.id == id { return shown(base, project.displayName) }
          for workroom in project.workrooms {
            if let descriptor = workroom.host, descriptor.id == id {
              return shown(descriptor, workroom.displayName)
            }
          }
        }
      }
      return nil
    }

    /// Whether the app's installer reaches hosts at all: never from a test process or a fixture
    /// launch, since a live host test's host is a real one, whose coding agents are not a test's
    /// to change.
    static var appEnabled: Bool {
      #if DEBUG
        if AppEnvironment.current.isTestProcess || AppEnvironment.current.isFixture {
          return false
        }
      #endif
      return true
    }

    /// The app's: the remote hosts its service connections are up to, through their drivers.
    static let app = Hosts(
      enabled: true,
      connected: {
        await HostConnectionManager.shared.connectedNow().filter { $0 != .local }
      },
      recorded: { RemoteHosts.shared.registry.recordedHosts },
      sync: { host, policy, owner in
        guard case .remote(let id) = host,
          let driver = RemoteHosts.shared.registry.existingDriver(holding: id)
        else { return .failed("Workroom couldn't find this host's driver.") }
        return await DaemonBootstrap.syncAgentHooks(
          policy, owner: owner, host: host, driver: driver, socket: driver.daemonSocket)
      },
      name: { shownName(of: $0) })
  }

  /// The `Defaults` keys it keeps its state in, and the Labs switch's (`AgentsLab`'s), which a
  /// connect reads off the main actor; a test passes keys on a throwaway suite.
  struct Keys: Sendable {
    var lab: Defaults.Key<Bool>
    var choice: Defaults.Key<AgentHooksChoice>
    var onMac: Defaults.Key<Bool>
    var hosts: Defaults.Key<[HostID]>
    var removeEverywhere: Defaults.Key<[HostID]>

    static var app: Keys {
      Keys(
        lab: .agentsLab, choice: .agentHooks, onMac: .agentHooksOnMac, hosts: .agentHooksHosts,
        removeEverywhere: .agentHooksRemoveEverywhere)
    }

    /// Whether this app wants the hooks: Agents on, and the hooks installed.
    var wanted: Bool { Defaults[lab] && Defaults[choice] == .installed }
  }

  /// What the Agents tab's offer line shows.
  enum OfferContent: Equatable {
    case hidden
    case offer
    case installing
    /// Installed: what came of it, and whether Codex asks the user to review them.
    case done(String, codexReview: Bool)
    case failed(String)
  }

  /// What the offer line shows after its own Install, until it is closed. Not kept across
  /// launches.
  enum OfferPhase: Equatable {
    case installing
    case done(String, codexReview: Bool)
    case failed(String)
  }

  /// Whether a change of the Labs switch went through, or waits for the user to confirm it.
  enum SwitchRequest: Equatable {
    case done
    case confirmTurnOff
  }

  // MARK: - What the views read

  /// This Mac's choice.
  private(set) var choice: AgentHooksChoice
  /// Each program's state on this Mac, as the last step left it.
  private(set) var programs: [CodingAgent: AgentHooksState] = Dictionary(
    uniqueKeysWithValues: CodingAgent.allCases.map { ($0, .checking) })
  /// A step on this Mac is under way.
  private(set) var isWorking = false
  /// The step under way, for its progress label.
  private(set) var working: AgentHooksRequest?
  /// Other apps (bundle ids, or `cli`) that want the hooks on this Mac, so a removal of this app's
  /// want alone keeps them.
  private(set) var otherOwners: [String] = []
  /// The profiles on this Mac the last removal couldn't reach and kept (`Profile.kept`), whose
  /// hooks may still be there: until a removal or an install goes through, the removal isn't done
  /// here. A `status` leaves it, since it can't tell.
  private(set) var unreached: [AgentHooksReport.Profile] = []
  /// What a person needs to know that the rows don't say: a step on this Mac that couldn't run, a
  /// profile a removal couldn't reach, or a host whose install or removal didn't go through. Nil
  /// when everything went as asked.
  private(set) var notice: String?
  private(set) var offerPhase: OfferPhase?
  /// Bumped at each change of the persisted marks (`Keys`), which are read straight from
  /// `Defaults`, so the views that read them follow.
  private(set) var revision = 0

  // MARK: - Its parts

  @ObservationIgnored private let lab: AgentsLab
  @ObservationIgnored private let keys: Keys
  /// The home folder whose Claude Code and Codex get the hooks, or nil for a process that must not
  /// touch one (`WorkroomSkill.defaultHome`: a hosted unit test, unless it passes its own).
  @ObservationIgnored let home: String?
  @ObservationIgnored private let homeIsTheUsers: Bool
  @ObservationIgnored let owner: String
  @ObservationIgnored private let runner: Runner
  @ObservationIgnored private let hosts: Hosts
  @ObservationIgnored private let teardown: @MainActor () -> Void
  /// The step under way; the next waits for it, so they run in the order asked.
  @ObservationIgnored private var last: Task<Void, Never>?
  @ObservationIgnored private var pending = 0
  @ObservationIgnored private var macNotice: String?
  @ObservationIgnored private var hostNotices: [HostID: String] = [:]
  /// The switch's value last handled, so the click and the key's observation act once.
  @ObservationIgnored private var handledLab: Bool?
  @ObservationIgnored private var following: Task<Void, Never>?

  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "AgentHooks")

  /// This app's owner on the Mac and on every host (`owner(forBundleID:)`).
  nonisolated static var thisAppOwner: String { owner(forBundleID: Bundle.main.bundleIdentifier) }

  /// The Dev builds' one bundle id, and the prefix of each workroom's own Dev build.
  nonisolated static let devOwner = "com.developwithstyle.workroom.dev"

  /// The owner a build records its want of the hooks as: its bundle id, except that every Dev
  /// build (`com.developwithstyle.workroom.dev`, and each workroom's `….dev.<name>`) is the one
  /// owner `devOwner`, so the builds of many workrooms don't each leave an owner behind that keeps
  /// the hooks installed for nobody. Stable and Nightly keep their own. A bundle with no id is
  /// `workroom-app`.
  nonisolated static func owner(forBundleID id: String?) -> String {
    guard let id else { return "workroom-app" }
    return id == devOwner || id.hasPrefix(devOwner + ".") ? devOwner : id
  }

  /// What the person calls `owner` (a bundle id, or `cli`).
  nonisolated static func ownerName(_ owner: String) -> String {
    switch Self.owner(forBundleID: owner) {
    case "com.developwithstyle.workroom": "Workroom"
    case "com.developwithstyle.workroom.nightly": "Workroom Nightly"
    case devOwner: "Workroom Dev"
    case "cli": "a terminal's workroom agent-hooks install"
    default: owner
    }
  }

  /// Who else wants the hooks on this Mac, as one phrase ("Workroom Nightly and Workroom Dev"),
  /// and whether it is more than one; nil for no one.
  nonisolated static func othersPhrase(_ owners: [String]) -> (String, plural: Bool)? {
    var names: [String] = []
    for owner in owners {
      let name = ownerName(owner)
      if !names.contains(name) { names.append(name) }
    }
    switch names.count {
    case 0: return nil
    case 1: return (names[0], plural: false)
    default:
      return (names.dropLast().joined(separator: ", ") + " and " + names.last!, plural: true)
    }
  }

  init(
    lab: AgentsLab = .shared,
    keys: Keys = .app,
    home: String? = WorkroomSkill.defaultHome(),
    owner: String = AgentHooksInstaller.thisAppOwner,
    runner: Runner? = nil,
    hosts: Hosts? = nil,
    teardown: @escaping @MainActor () -> Void = { AgentsLabTeardown.releaseAll() }
  ) {
    self.lab = lab
    self.keys = keys
    self.home = home
    self.homeIsTheUsers = home == NSHomeDirectory() && WorkroomSkill.defaultHome() == home
    self.owner = owner
    self.runner = runner ?? Self.defaultRunner()
    self.hosts = hosts ?? Self.defaultHosts()
    self.teardown = teardown
    choice = Defaults[keys.choice]
  }

  private static func defaultRunner() -> Runner {
    #if DEBUG
      // A fixture launch installs nothing anywhere: the CLI is faked.
      if AppEnvironment.current.isFixture {
        return { arguments, home, _ in await FixtureAgentHooks.shared.run(arguments, home: home) }
      }
    #endif
    return { arguments, home, variables in
      try await WorkroomCLI.shared.agentHooks(arguments, home: home, variables: variables)
    }
  }

  private static func defaultHosts() -> Hosts {
    Hosts.appEnabled ? .app : .none
  }

  // MARK: - The offer

  /// What the offer line shows: the offer while Agents is on and the hooks were never offered,
  /// or what came of its own Install until that is closed.
  nonisolated static func offerContent(
    labOn: Bool, choice: AgentHooksChoice, phase: OfferPhase?
  ) -> OfferContent {
    guard labOn else { return .hidden }
    switch phase {
    case .installing: return .installing
    case .done(let said, let codexReview): return .done(said, codexReview: codexReview)
    case .failed(let why): return .failed(why)
    case nil: return choice == .notOffered ? .offer : .hidden
    }
  }

  var offerContent: OfferContent {
    Self.offerContent(labOn: lab.isOn, choice: choice, phase: offerPhase)
  }

  /// The offer's ×: the offer goes until the hooks are removed; after its Install, the line it
  /// left goes.
  func dismissOffer() {
    if offerPhase != nil {
      offerPhase = nil
    } else if choice == .notOffered {
      setChoice(.dismissed)
    }
  }

  // MARK: - Install and Remove

  /// Installs the hooks on this Mac now, and on each host: those connected now at once, the rest
  /// as each connects. Supersedes a Remove everywhere not yet done. Nothing while Agents is off.
  func install(fromOffer: Bool = false) {
    guard lab.isOn else { return }
    setChoice(.installed)
    Self.editMarks { Defaults[keys.removeEverywhere] = [] }
    if fromOffer { offerPhase = .installing }
    hostNotices = [:]
    publishNotice()
    run(.install)
    syncConnectedHosts()
  }

  /// Settings ▸ Labs ▸ Remove: the hooks go for every app, from this Mac now and from each host
  /// config records, at once for those connected now and at its next connect for the rest. The
  /// offer comes back.
  func removeEverywhere() {
    setChoice(.notOffered)
    offerPhase = nil
    let wanted = [HostID.local] + hosts.recorded()
    Self.editMarks {
      var pendingHere = Defaults[keys.removeEverywhere]
      for host in wanted where !pendingHere.contains(host) { pendingHere.append(host) }
      Defaults[keys.removeEverywhere] = pendingHere
    }
    hostNotices = [:]
    publishNotice()
    run(.removeAll)
    syncConnectedHosts()
  }

  /// Asks each program's state on this Mac again, unless a step is under way (which asks once it's
  /// done).
  func refresh() {
    guard !isWorking else { return }
    run(.status)
  }

  /// Whether a Remove now would change anything: the hooks wanted or installed here, a removal here
  /// not done yet (one that kept a profile it couldn't reach, say), or a host config still records
  /// that this app installed on and no Remove everywhere waits for already. Remove's reason to
  /// show.
  var hasSomethingToRemove: Bool {
    _ = revision
    if choice == .installed || Defaults[keys.onMac] || programs.values.contains(.installed)
      || !unreached.isEmpty || Defaults[keys.removeEverywhere].contains(.local)
    {
      return true
    }
    let recorded = Set(hosts.recorded())
    let waiting = Set(Defaults[keys.removeEverywhere])
    return Defaults[keys.hosts].contains { recorded.contains($0) && !waiting.contains($0) }
  }

  /// How many hosts config still records wait for a Remove everywhere at their next connect.
  var hostsAwaitingRemoval: Int {
    _ = revision
    let recorded = Set(hosts.recorded())
    return Defaults[keys.removeEverywhere].filter { $0 != .local && recorded.contains($0) }
      .count
  }

  // MARK: - The Labs switch

  /// Turning Agents off asks first while this app may have hooks installed.
  var turningOffNeedsConfirmation: Bool {
    choice == .installed || Defaults[keys.onMac]
  }

  /// The Labs switch: on, or off with nothing to remove, at once; off with hooks installed waits
  /// for `confirmTurnOff`. Turning it on installs nothing.
  func requestLab(_ on: Bool) -> SwitchRequest {
    if !on, turningOffNeedsConfirmation { return .confirmTurnOff }
    lab.set(on)
    labChanged(to: on)
    return .done
  }

  /// The user confirmed turning Agents off: it goes off, every held request is released, and this
  /// app's want of the hooks goes from this Mac and from each host (those connected now at once).
  func confirmTurnOff() {
    lab.set(false)
    labChanged(to: false)
  }

  /// At launch: follows the switch from now on, starting with its value now.
  func follow() {
    guard following == nil else { return }
    let lab = self.lab
    following = Task { [weak self] in
      for await on in lab.updates() {
        guard let self else { return }
        self.labChanged(to: on)
      }
    }
  }

  /// The switch is `on` now (from the click, or the key's observation; the second is ignored).
  /// Off, held requests are released and this Mac and the connected hosts reconcile. The value at
  /// launch reconciles this Mac alone: each host reconciles at its connect.
  func labChanged(to on: Bool) {
    guard handledLab != on else { return }
    let atLaunch = handledLab == nil
    handledLab = on
    if !on { teardown() }
    reconcile()
    if !atLaunch, !on { syncConnectedHosts() }
  }

  // MARK: - This Mac

  /// This Mac, by the rule above: the step it started, or nil when there is none to take.
  @discardableResult
  func reconcile() -> Task<Void, Never>? {
    if Defaults[keys.removeEverywhere].contains(.local) { return run(.removeAll) }
    if choice == .installed {
      if lab.isOn { return run(.install) }
      // Agents went off (here, or while the app wasn't running): the offer comes back with it.
      setChoice(.notOffered)
      offerPhase = nil
      return run(.removeOwn)
    }
    if Defaults[keys.onMac] { return run(.removeOwn) }
    return nil
  }

  /// Runs `request` on this Mac after whatever is under way, then asks each program's state. An
  /// install marks this Mac first; a removal unmarks it once it went through for every profile
  /// while the hooks aren't wanted.
  @discardableResult
  private func run(_ request: AgentHooksRequest) -> Task<Void, Never>? {
    guard let home else { return nil }
    if request == .install { Defaults[keys.onMac] = true }
    let previous = last
    pending += 1
    isWorking = true
    let task = Task { [weak self] in
      await previous?.value
      guard let self else { return }
      self.working = request
      await self.perform(request, home: home)
      self.pending -= 1
      if self.pending == 0 {
        self.isWorking = false
        self.working = nil
      }
    }
    last = task
    return task
  }

  private func perform(_ request: AgentHooksRequest, home: String) async {
    let variables =
      homeIsTheUsers ? WorkroomSkill.agentVariables(from: await ShellEnvironment.refresh()) : [:]
    var failures: [CodingAgent: String] = [:]
    var said: String?
    var report: AgentHooksReport?
    var answered: AgentHooksReport?
    do {
      let ran = try await runner(request.arguments(owner: owner), home, variables)
      answered = ran
      Self.logger.notice(
        "agent hooks \(request.arguments(owner: self.owner).first ?? "", privacy: .public): \(ran.profiles.map { "\($0.agent.rawValue) \($0.state)" }.joined(separator: ", "), privacy: .public)"
      )
      for program in CodingAgent.allCases {
        if case .failed(let why) = Self.state(of: program, in: ran.profiles) {
          failures[program] = why
        }
      }
      // A profile the removal kept (its program not found while its folder is there, say) may
      // still have the hooks, so the removal isn't done: this Mac stays marked, and due a Remove
      // everywhere, until one reaches it.
      if request != .status {
        unreached = request.isRemoval ? ran.profiles.filter { $0.kept && !$0.state.isFailed } : []
      }
      if request.isRemoval, failures.isEmpty, !ran.profiles.contains(where: \.kept) {
        if request == .removeAll {
          Self.editMarks { Defaults[keys.removeEverywhere].removeAll { $0 == .local } }
        }
        if !wanted { Defaults[keys.onMac] = false }
      }
      report = request == .status ? ran : nil
    } catch {
      Self.logger.error("agent hooks: \(error.localizedDescription, privacy: .public)")
      said = Self.couldnt(request, on: "this Mac", why: error.localizedDescription)
    }
    // A removal's own answer says nothing of a profile it kept for another app, nor of one it
    // never had to look at, so each step ends with the state as `status` sees it.
    if report == nil, said == nil {
      report =
        (try? await runner(AgentHooksRequest.status.arguments(owner: owner), home, variables))
        ?? answered
    }
    if let report {
      for program in CodingAgent.allCases {
        programs[program] =
          failures[program].map { .failed($0) }
          ?? Self.state(of: program, in: report.profiles)
      }
      otherOwners = report.owners.filter { $0 != owner }.sorted()
    } else if let said {
      for program in CodingAgent.allCases where programs[program] == .checking {
        programs[program] = .failed(said)
      }
    }
    macNotice = said
    publishNotice()
    if request == .install, offerPhase == .installing {
      offerPhase = said.map { .failed($0) } ?? Self.offerOutcome(programs)
    }
  }

  /// Whether this app wants the hooks now.
  private var wanted: Bool { lab.isOn && choice == .installed }

  private func setChoice(_ value: AgentHooksChoice) {
    Defaults[keys.choice] = value
    choice = value
  }

  /// One program's state from its profiles (there may be several Claude profiles): a failure
  /// first, then installed anywhere, then not installed, then not found. No profile at all is not
  /// installed.
  nonisolated static func state(
    of program: CodingAgent, in profiles: [AgentHooksReport.Profile]
  ) -> AgentHooksState {
    let mine = profiles.filter { $0.agent == program }
    if let failed = mine.first(where: \.state.isFailed) { return failed.state }
    if mine.contains(where: { $0.state == .installed }) { return .installed }
    if mine.contains(where: { $0.state == .notInstalled }) { return .notInstalled }
    if mine.contains(where: { $0.state == .notFound }) { return .notFound }
    return .notInstalled
  }

  /// What the offer line says once its Install is done.
  nonisolated static func offerOutcome(_ programs: [CodingAgent: AgentHooksState])
    -> OfferPhase
  {
    let failed = CodingAgent.allCases.compactMap { program -> String? in
      guard case .failed(let why) = programs[program] else { return nil }
      return "\(program.name)'s hooks couldn't be installed: \(why)"
    }
    if !failed.isEmpty { return .failed(failed.joined(separator: " ")) }
    let installed = CodingAgent.allCases.filter { programs[$0] == .installed }
    guard !installed.isEmpty else {
      return .failed(
        "Workroom didn't find \(CodingAgent.namesWithOr) on this Mac, so nothing was installed. Once "
          + "you set one up, Workroom installs the hooks the next time it opens.")
    }
    let names = CodingAgent.listed(installed.map(\.name), joinedBy: "and")
    return .done("Installed for \(names).", codexReview: installed.contains(.codex))
  }

  /// What Labs says of the profiles a removal couldn't reach (`unreached`), or nil for none.
  nonisolated static func unreachedNotice(_ profiles: [AgentHooksReport.Profile]) -> String? {
    let lines = profiles.map { profile -> String in
      let name = profile.agent.name
      let path = (profile.path as NSString).abbreviatingWithTildeInPath
      return "Workroom didn't find \(name) on this Mac, so its hooks may still be installed in "
        + "\(path). Workroom tries again the next time it opens, or when you click Remove."
    }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }

  nonisolated private static func couldnt(
    _ request: AgentHooksRequest, on place: String, why: String
  ) -> String {
    switch request {
    case .install: "Workroom's hooks couldn't be installed on \(place): \(why)"
    case .removeOwn, .removeAll: "Workroom's hooks couldn't be removed from \(place) yet: \(why)"
    case .status: "Workroom couldn't check its hooks on \(place): \(why)"
    }
  }

  // MARK: - Hosts

  /// What a connect to `host` does with the hooks, by the rule above. Read straight from
  /// `Defaults`, off the main actor, as the other host syncs' policies are: a connect never waits
  /// on the main thread for it.
  nonisolated static func hostPlan(
    for host: HostID, keys: Keys = .app, owner: String = thisAppOwner,
    enabled: Bool = Hosts.appEnabled
  ) -> HostPlan {
    guard enabled else { return .leave }
    if Defaults[keys.removeEverywhere].contains(host) {
      return HostPlan(policy: .remove, owner: .everyone)
    }
    return HostPlan(policy: keys.wanted ? .install : .remove, owner: .app(owner))
  }

  /// Guards every read-modify-write of the host marks and the pending Remove everywhere
  /// (`Keys.hosts`, `Keys.removeEverywhere`): connects to several hosts at once each mark theirs
  /// off the main actor while the main actor unmarks, and an unguarded append would lose one.
  /// Held only for the write itself, never across a wait, so a connect never waits on another.
  nonisolated private static let marks = NSLock()

  nonisolated private static func editMarks(_ edit: () -> Void) {
    marks.withLock(edit)
  }

  /// A connect to `host` is about to sync the hooks (`DaemonBootstrap.connect`): an install marks
  /// the host first, so however it ends, the host stays due its removal. A new mark is told to
  /// `marked`, which by default has the app's installer refresh what Labs shows.
  nonisolated static func beginHostSync(
    for host: HostID, keys: Keys = .app, owner: String = thisAppOwner,
    enabled: Bool = Hosts.appEnabled,
    marked: @Sendable () -> Void = {
      Task { @MainActor in AgentHooksInstaller.shared.marksChanged() }
    }
  ) -> HostPlan {
    let plan = hostPlan(for: host, keys: keys, owner: owner, enabled: enabled)
    guard plan.policy == .install else { return plan }
    var added = false
    editMarks {
      guard !Defaults[keys.hosts].contains(host) else { return }
      Defaults[keys.hosts].append(host)
      added = true
    }
    if added { marked() }
    return plan
  }

  /// `hostPlan`, for this installer's keys, owner and hosts.
  func hostPlan(for host: HostID) -> HostPlan {
    Self.hostPlan(for: host, keys: keys, owner: owner, enabled: hosts.enabled)
  }

  /// `beginHostSync`, for this installer's keys, owner and hosts.
  func beginHostSync(for host: HostID) -> HostPlan {
    defer { revision += 1 }
    return Self.beginHostSync(
      for: host, keys: keys, owner: owner, enabled: hosts.enabled, marked: {})
  }

  /// A host mark changed off the main actor: the views that read the marks follow.
  func marksChanged() {
    revision += 1
  }

  /// A host's sync is done. A removal that went through unmarks the host (and drops its pending
  /// Remove everywhere); a failure is said in Labs, except a routine removal on a host this app
  /// never installed on (a kept older daemon without `agent-hooks`, say), which is only logged.
  func hostSynced(
    _ host: HostID, plan: HostPlan, result: DaemonBootstrap.Outcome.WorkroomSkill?
  ) {
    let speaks = plan.owner == .everyone || Defaults[keys.hosts].contains(host)
    let action =
      plan.policy == .install ? "install" : plan.owner == .everyone ? "remove --all" : "remove"
    Self.logger.notice(
      "agent hooks \(action, privacy: .public) on \(Self.order(host), privacy: .public): \(result?.summary ?? "nothing ran", privacy: .public)"
    )
    let name = hosts.name(host) ?? "a remote host"
    var removed = false
    switch (plan.policy, result) {
    case (.install, .done(let entries)):
      hostNotices[host] = Self.hostNotice(failing: entries, installing: true, on: name)
    case (.install, .failed(let why)):
      hostNotices[host] = Self.couldnt(.install, on: name, why: why)
    // A profile the removal kept may still have the hooks: the host stays marked and due it.
    case (.remove, .done(let entries))
    where !entries.contains(where: { $0.state == "failed" || $0.kept }):
      removed = true
      hostNotices[host] = nil
    case (.remove, .done(let entries)):
      hostNotices[host] =
        speaks ? Self.hostNotice(failing: entries, installing: false, on: name) : nil
    case (.remove, .failed(let why)):
      hostNotices[host] = speaks ? Self.couldnt(.removeAll, on: name, why: why) : nil
    case (.install, nil), (.remove, nil), (.leave, _):
      break
    }
    if removed {
      let unmark = !wanted
      Self.editMarks {
        if plan.owner == .everyone { Defaults[keys.removeEverywhere].removeAll { $0 == host } }
        if unmark { Defaults[keys.hosts].removeAll { $0 == host } }
      }
    }
    publishNotice()
  }

  /// A connect's sync is done (`DaemonBootstrap.connect`). Its plan was taken as the connect
  /// began, and `syncConnectedHosts` passes over a host still connecting, so an Install or Remove
  /// clicked meanwhile syncs the host again, by the plan as it is now. A finished Remove
  /// everywhere's routine removal after it isn't a change: it is still a removal.
  func connectSynced(
    _ host: HostID, plan: HostPlan, result: DaemonBootstrap.Outcome.WorkroomSkill?
  ) {
    hostSynced(host, plan: plan, result: result)
    guard hosts.enabled else { return }
    let now = hostPlan(for: host)
    let changed =
      now.policy != plan.policy || (now.owner == .everyone && plan.owner != .everyone)
    guard changed, now.policy != .leave else { return }
    let next = beginHostSync(for: host)
    let hosts = self.hosts
    Task { [weak self] in
      let result = await hosts.sync(host, next.policy, next.owner)
      self?.connectSynced(host, plan: next, result: result)
    }
  }

  /// Syncs each host connected now by its plan, all at once; the rest sync at their connect.
  @discardableResult
  func syncConnectedHosts() -> Task<Void, Never>? {
    guard hosts.enabled else { return nil }
    let hosts = self.hosts
    return Task { [weak self] in
      let connected = await hosts.connected()
      guard let self else { return }
      let plans = connected.map { ($0, self.beginHostSync(for: $0)) }
        .filter { $0.1.policy != .leave }
      await withTaskGroup(of: (HostID, HostPlan, DaemonBootstrap.Outcome.WorkroomSkill?).self) {
        group in
        for (host, plan) in plans {
          group.addTask { (host, plan, await hosts.sync(host, plan.policy, plan.owner)) }
        }
        for await (host, plan, result) in group {
          self.hostSynced(host, plan: plan, result: result)
        }
      }
    }
  }

  nonisolated private static func hostNotice(
    failing entries: [DaemonBootstrap.Outcome.WorkroomSkill.Entry], installing: Bool,
    on host: String
  ) -> String? {
    let lines = entries.compactMap { entry -> String? in
      let name = CodingAgent(rawValue: entry.agent)?.name ?? entry.agent
      if entry.state == "failed" {
        let why = entry.message ?? "unknown error"
        return installing
          ? "On \(host), \(name)'s hooks couldn't be installed: \(why)"
          : "On \(host), \(name)'s hooks couldn't be removed yet: \(why)"
      }
      guard !installing, entry.kept else { return nil }
      return "Workroom didn't find \(name) on \(host), so its hooks may still be installed in "
        + "\(entry.path). Workroom tries again the next time it connects, or when you click Remove."
    }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }

  private func publishNotice() {
    let lines =
      [macNotice, Self.unreachedNotice(unreached)].compactMap { $0 }
      + hostNotices.sorted { Self.order($0.key) < Self.order($1.key) }.map(\.value)
    notice = lines.isEmpty ? nil : lines.joined(separator: "\n")
    revision += 1
  }

  /// A host as the notices are ordered and the log names it: its id, as the preferences keep it.
  nonisolated private static func order(_ host: HostID) -> String {
    HostID.bridge.serialize(host) ?? ""
  }
}
