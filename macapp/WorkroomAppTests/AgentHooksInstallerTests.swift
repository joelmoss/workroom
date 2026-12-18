import Defaults
import HostDrivers
import WorkroomDomain
import XCTest

@testable import Workroom

/// Agents' hooks for Claude Code and Codex (#768, #769): the offer, Install and Remove, the Labs
/// switch going off, and what each host's connect does with them. Every test runs on keys in a
/// throwaway suite and a fake CLI, so none writes the app's own settings or any real profile; the
/// one that runs the bundled CLI asks only `status`, which changes nothing, of an empty throwaway
/// home.
@MainActor
final class AgentHooksInstallerTests: XCTestCase {
  /// A fake `workroom agent-hooks`: records each call's arguments and answers from a script.
  private final class FakeCLI: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    private var installed = false
    /// Profiles that fail, by agent, with why.
    var failing: [String: String] = [:]
    /// Agents whose profile a removal can't reach: their program isn't found, so it's kept.
    var keeping: Set<String> = []
    var owners: [String] = []
    var throwing: Error?

    var arguments: [[String]] { lock.withLock { calls } }
    /// Each call's first two words, `status` alone.
    var actions: [String] {
      arguments.map { $0.prefix(2).joined(separator: " ") }
        .map { $0.hasPrefix("status") ? "status" : $0 }
    }

    func run(_ arguments: [String]) throws -> AgentHooksReport {
      try lock.withLock {
        calls.append(arguments)
        if let throwing { throw throwing }
        switch arguments.first {
        case "install": installed = true
        case "remove": installed = false
        default: break
        }
        let state: AgentHooksState = installed ? .installed : .notInstalled
        let profiles = CodingAgent.allCases.map { agent in
          let path = "/h/.\(agent.rawValue)"
          if keeping.contains(agent.rawValue) {
            let removing = arguments.first == "remove"
            return AgentHooksReport.Profile(
              agent: agent, path: path, state: .notFound, kept: removing)
          }
          return AgentHooksReport.Profile(
            agent: agent, path: path, state: failing[agent.rawValue].map { .failed($0) } ?? state)
        }
        return AgentHooksReport(profiles: profiles, owners: owners)
      }
    }
  }

  /// Host syncs as a fake connect makes them.
  private final class FakeHosts: @unchecked Sendable {
    private let lock = NSLock()
    var connected: [HostID] = []
    var recorded: [HostID] = []
    var result: DaemonBootstrap.Outcome.WorkroomSkill = .done([])
    var names: [HostID: String] = [:]
    private var synced:
      [(HostID, DaemonBootstrap.WorkroomSkillPolicy, DaemonBootstrap.AgentHooksOwner)] = []

    var syncs: [(HostID, DaemonBootstrap.WorkroomSkillPolicy, DaemonBootstrap.AgentHooksOwner)] {
      lock.withLock { synced }
    }

    func hosts() -> AgentHooksInstaller.Hosts {
      AgentHooksInstaller.Hosts(
        enabled: true,
        connected: { [self] in lock.withLock { connected } },
        recorded: { [self] in lock.withLock { recorded } },
        sync: { [self] host, policy, owner in
          lock.withLock {
            synced.append((host, policy, owner))
            return result
          }
        },
        name: { [self] host in lock.withLock { names[host] } })
    }
  }

  private var suiteName = ""
  private var suite: UserDefaults!
  private var keys: AgentHooksInstaller.Keys!
  private var lab: AgentsLab!
  private var cli: FakeCLI!
  private var fakeHosts: FakeHosts!
  private var teardowns = 0

  private let hostA = HostID.remote(UUID(uuidString: "00000000-0000-0000-0000-00000000000a")!)
  private let hostB = HostID.remote(UUID(uuidString: "00000000-0000-0000-0000-00000000000b")!)
  private let owner = "com.example.workroom.test"

  override func setUp() {
    super.setUp()
    suiteName = "AgentHooksInstallerTests.\(UUID().uuidString)"
    suite = UserDefaults(suiteName: suiteName)
    keys = AgentHooksInstaller.Keys(
      lab: .init("agentsLab", default: false, suite: suite),
      choice: .init("agentHooks", default: .notOffered, suite: suite),
      onMac: .init("agentHooksOnMac", default: false, suite: suite),
      hosts: .init("agentHooksHosts", default: [], suite: suite),
      removeEverywhere: .init("agentHooksRemoveEverywhere", default: [], suite: suite))
    lab = AgentsLab(key: keys.lab)
    cli = FakeCLI()
    fakeHosts = FakeHosts()
    teardowns = 0
  }

  override func tearDown() {
    suite.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  private func installer(home: String? = "/nonexistent-test-home") -> AgentHooksInstaller {
    let cli = self.cli!
    return AgentHooksInstaller(
      lab: lab, keys: keys, home: home, owner: owner,
      runner: { arguments, _, _ in try cli.run(arguments) },
      hosts: fakeHosts.hosts(),
      teardown: { [weak self] in self?.teardowns += 1 })
  }

  /// Waits for every step queued on this Mac.
  private func settle(_ installer: AgentHooksInstaller) async {
    for _ in 0..<200 where installer.isWorking {
      try? await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertFalse(installer.isWorking)
  }

  private func waitForSyncs(_ count: Int) async {
    for _ in 0..<200 where fakeHosts.syncs.count < count {
      try? await Task.sleep(for: .milliseconds(5))
    }
    // Their results land on the main actor just after.
    try? await Task.sleep(for: .milliseconds(20))
  }

  // MARK: - The CLI

  func testTheKeyIsTheAppsAndNeverOffered() {
    XCTAssertEqual(Defaults.Keys.agentHooks.name, "agentHooks")
    XCTAssertEqual(Defaults.Keys.agentHooks.defaultValue, .notOffered)
    XCTAssertTrue(Defaults.Keys.agentHooks.suite === UserDefaults.app, "declared suite: .app")
    XCTAssertTrue(Defaults.Keys.agentHooksRemoveEverywhere.suite === UserDefaults.app)
  }

  func testEachRequestsArgumentsNameThisAppAsOwnerOrEveryone() {
    XCTAssertEqual(AgentHooksRequest.install.arguments(owner: "a"), ["install", "--owner", "a"])
    XCTAssertEqual(AgentHooksRequest.removeOwn.arguments(owner: "a"), ["remove", "--owner", "a"])
    XCTAssertEqual(AgentHooksRequest.removeAll.arguments(owner: "a"), ["remove", "--all"])
    XCTAssertEqual(AgentHooksRequest.status.arguments(owner: "a"), ["status"])
  }

  /// The hosts keys are read as `HostID.bridge` stores them: `local`, or the host's id as
  /// `UUID.uuidString` writes it. A string that is neither is dropped.
  func testStoredHostsRead() {
    let id = "00000000-0000-0000-0000-00000000000A"
    suite.set(["local", id, "not-a-host"], forKey: keys.removeEverywhere.name)
    XCTAssertEqual(Defaults[keys.removeEverywhere], [.local, hostA])
    Defaults[keys.hosts] = [hostA, .local]
    XCTAssertEqual(suite.stringArray(forKey: keys.hosts.name), [id, "local"])
  }

  /// The real bundled CLI's `status`, which changes nothing, in an empty throwaway home: its
  /// envelope decodes, with both programs and no owner.
  func testTheBundledCLIsStatusDecodes() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(
      "agent-hooks-tests-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: home) }

    let report = try await WorkroomCLI.shared.agentHooks(
      ["status"], home: home.path, variables: [:])
    XCTAssertEqual(Set(report.profiles.map(\.agent)), Set(CodingAgent.allCases))
    XCTAssertTrue(report.owners.isEmpty)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: home.appendingPathComponent(".local").path),
      "status writes nothing")
  }

  /// A program with several profiles: a failure wins, then installed anywhere, then not
  /// installed, then not found; none at all is not installed.
  func testAProgramsStateFromItsProfiles() {
    typealias P = AgentHooksReport.Profile
    let claude = { (state: AgentHooksState) in P(agent: .claude, path: "/p\(state)", state: state) }
    XCTAssertEqual(
      AgentHooksInstaller.state(
        of: .claude, in: [claude(.installed), claude(.failed("x")), claude(.failed("y"))]),
      .failed("x"))
    XCTAssertEqual(
      AgentHooksInstaller.state(of: .claude, in: [claude(.notInstalled), claude(.installed)]),
      .installed)
    XCTAssertEqual(
      AgentHooksInstaller.state(of: .claude, in: [claude(.notFound), claude(.notInstalled)]),
      .notInstalled)
    XCTAssertEqual(AgentHooksInstaller.state(of: .claude, in: [claude(.notFound)]), .notFound)
    XCTAssertEqual(AgentHooksInstaller.state(of: .codex, in: [claude(.installed)]), .notInstalled)
  }

  // MARK: - The offer

  func testTheOfferShowsOnlyWhileAgentsIsOnAndItWasNeverOffered() {
    typealias I = AgentHooksInstaller
    XCTAssertEqual(I.offerContent(labOn: true, choice: .notOffered, phase: nil), .offer)
    XCTAssertEqual(I.offerContent(labOn: false, choice: .notOffered, phase: nil), .hidden)
    XCTAssertEqual(I.offerContent(labOn: true, choice: .dismissed, phase: nil), .hidden)
    XCTAssertEqual(I.offerContent(labOn: true, choice: .installed, phase: nil), .hidden)
    XCTAssertEqual(
      I.offerContent(labOn: true, choice: .installed, phase: .installing), .installing,
      "its own Install shows it working")
    XCTAssertEqual(
      I.offerContent(labOn: false, choice: .installed, phase: .installing), .hidden)
  }

  func testDismissingTheOfferHidesItUntilTheHooksAreRemoved() async {
    lab.set(true)
    let installer = installer()
    XCTAssertEqual(installer.offerContent, .offer)
    installer.dismissOffer()
    XCTAssertEqual(installer.offerContent, .hidden)
    XCTAssertEqual(Defaults[keys.choice], .dismissed, "kept")
    XCTAssertEqual(installer.offerContent, .hidden)
    XCTAssertTrue(cli.arguments.isEmpty, "dismissing runs nothing")

    installer.install()
    await settle(installer)
    installer.removeEverywhere()
    await settle(installer)
    XCTAssertEqual(installer.offerContent, .offer, "removed, it's offered again")
  }

  /// The offer's Install installs for this app and says what came of it, with Codex's review.
  func testTheOffersInstallInstallsAndSaysCodexReviewsThem() async {
    lab.set(true)
    let installer = installer()
    installer.install(fromOffer: true)
    XCTAssertEqual(installer.offerContent, .installing)
    XCTAssertTrue(installer.isWorking)
    XCTAssertTrue(Defaults[keys.onMac], "marked before it runs")
    await settle(installer)

    XCTAssertEqual(cli.arguments, [["install", "--owner", owner], ["status"]])
    XCTAssertEqual(installer.choice, .installed)
    XCTAssertEqual(installer.programs[.claude], .installed)
    XCTAssertEqual(installer.programs[.codex], .installed)
    XCTAssertEqual(installer.programs[.pi], .installed)
    XCTAssertEqual(installer.programs[.omp], .installed)
    XCTAssertEqual(
      installer.offerContent,
      .done("Installed for Claude Code, Codex, Pi and Oh My Pi.", codexReview: true))
    installer.dismissOffer()
    XCTAssertEqual(installer.offerContent, .hidden, "closed, and not offered again")
  }

  func testAnInstallThatFailsSaysWhyInTheOfferAndTheRow() async {
    lab.set(true)
    cli.failing = ["codex": "codex plugin add timed out"]
    let installer = installer()
    installer.install(fromOffer: true)
    await settle(installer)
    XCTAssertEqual(installer.programs[.codex], .failed("codex plugin add timed out"))
    XCTAssertEqual(installer.programs[.claude], .installed)
    XCTAssertEqual(
      installer.offerContent,
      .failed("Codex's hooks couldn't be installed: codex plugin add timed out"))
  }

  func testInstallIsANoOpWhileAgentsIsOff() async {
    let installer = installer()
    installer.install()
    await settle(installer)
    XCTAssertTrue(cli.arguments.isEmpty)
    XCTAssertEqual(installer.choice, .notOffered)
  }

  // MARK: - Remove everywhere

  /// Remove runs `remove --all` here now and on each host connected now, and keeps every other
  /// recorded host due it at its next connect.
  func testRemoveRemovesForEveryAppHereAndOnEveryHost() async {
    lab.set(true)
    fakeHosts.connected = [hostA]
    fakeHosts.recorded = [hostA, hostB]
    let installer = installer()
    installer.install()
    await settle(installer)
    await waitForSyncs(1)

    installer.removeEverywhere()
    await settle(installer)
    await waitForSyncs(2)

    XCTAssertEqual(cli.actions, ["install --owner", "status", "remove --all", "status"])
    XCTAssertEqual(installer.choice, .notOffered)
    XCTAssertFalse(Defaults[keys.onMac], "unmarked once it went through")
    XCTAssertEqual(fakeHosts.syncs.last?.0, hostA)
    XCTAssertEqual(fakeHosts.syncs.last?.1, .remove)
    XCTAssertEqual(fakeHosts.syncs.last?.2, .everyone)
    XCTAssertEqual(
      Defaults[keys.removeEverywhere], [hostB],
      "this Mac and the connected host are done; the other waits for its connect")

    let plan = installer.beginHostSync(for: hostB)
    XCTAssertEqual(plan, .init(policy: .remove, owner: .everyone))
    installer.hostSynced(hostB, plan: plan, result: .done([]))
    XCTAssertEqual(Defaults[keys.removeEverywhere], [], "done everywhere")
    XCTAssertEqual(
      installer.hostPlan(for: hostB), .init(policy: .remove, owner: .app(owner)),
      "after that, the routine removal for this app")
  }

  /// Install clicked while a host was connecting: its connect synced the plan it began with (a
  /// removal), so the host syncs again by the install; one that already matches syncs once.
  func testAConnectsSyncFollowsAnInstallClickedWhileItConnected() async {
    lab.set(true)
    let installer = installer()
    let begun = installer.beginHostSync(for: hostA)
    XCTAssertEqual(begun.policy, .remove)
    installer.install()
    await settle(installer)

    installer.connectSynced(hostA, plan: begun, result: .done([]))
    await waitForSyncs(1)
    XCTAssertEqual(fakeHosts.syncs.count, 1)
    XCTAssertEqual(fakeHosts.syncs.first?.0, hostA)
    XCTAssertEqual(fakeHosts.syncs.first?.1, .install)

    installer.connectSynced(hostB, plan: installer.beginHostSync(for: hostB), result: .done([]))
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(fakeHosts.syncs.count, 1, "a connect that synced the plan as it is is done")
  }

  /// A Remove everywhere this Mac couldn't finish is tried again at the next launch.
  func testARemovalThatFailedHereIsTriedAgain() async {
    lab.set(true)
    cli.failing = ["claude": "claude plugin marketplace remove failed"]
    let installer = installer()
    installer.removeEverywhere()
    await settle(installer)
    XCTAssertEqual(Defaults[keys.removeEverywhere], [.local])
    XCTAssertEqual(installer.programs[.claude], .failed("claude plugin marketplace remove failed"))

    cli.failing = [:]
    let relaunched = self.installer()
    relaunched.labChanged(to: true)
    await settle(relaunched)
    XCTAssertEqual(cli.actions.suffix(2), ["remove --all", "status"])
    XCTAssertEqual(Defaults[keys.removeEverywhere], [])
  }

  /// Install after a Remove everywhere supersedes it: the hosts it hadn't reached get an install.
  func testInstallSupersedesARemoveEverywhereNotYetDone() async {
    lab.set(true)
    fakeHosts.recorded = [hostB]
    let installer = installer()
    installer.removeEverywhere()
    await settle(installer)
    XCTAssertEqual(Defaults[keys.removeEverywhere], [hostB])
    installer.install()
    await settle(installer)
    XCTAssertEqual(Defaults[keys.removeEverywhere], [])
    XCTAssertEqual(installer.hostPlan(for: hostB), .init(policy: .install, owner: .app(owner)))
  }

  // MARK: - The Labs switch

  func testTurningAgentsOnInstallsNothing() async {
    let installer = installer()
    XCTAssertEqual(installer.requestLab(true), .done)
    await settle(installer)
    XCTAssertTrue(lab.isOn)
    XCTAssertTrue(cli.arguments.isEmpty)
    XCTAssertEqual(installer.offerContent, .offer)
  }

  func testTurningAgentsOffWithNothingInstalledAsksNothing() async {
    lab.set(true)
    let installer = installer()
    installer.labChanged(to: true)
    XCTAssertEqual(installer.requestLab(false), .done)
    await settle(installer)
    XCTAssertFalse(lab.isOn)
    XCTAssertEqual(teardowns, 1, "held requests are released all the same")
    XCTAssertTrue(cli.arguments.isEmpty)
  }

  /// Off with the hooks installed asks first, and changes nothing until confirmed; confirmed, it
  /// releases held requests, removes this app's want here and on each connected host, and the
  /// offer comes back for the next time Agents is on.
  func testTurningAgentsOffWithHooksInstalledAsksThenRemovesThisAppsWant() async {
    lab.set(true)
    fakeHosts.connected = [hostA]
    let installer = installer()
    installer.labChanged(to: true)
    installer.install()
    await settle(installer)
    await waitForSyncs(1)
    XCTAssertEqual(fakeHosts.syncs.last?.1, .install)
    XCTAssertEqual(Defaults[keys.hosts], [hostA], "marked")

    XCTAssertEqual(installer.requestLab(false), .confirmTurnOff)
    XCTAssertTrue(lab.isOn, "nothing changes until it's confirmed")
    XCTAssertEqual(teardowns, 0)

    installer.confirmTurnOff()
    XCTAssertFalse(lab.isOn)
    XCTAssertEqual(teardowns, 1)
    await settle(installer)
    await waitForSyncs(2)
    XCTAssertEqual(cli.actions.suffix(2), ["remove --owner", "status"])
    XCTAssertEqual(cli.arguments.suffix(2).first, ["remove", "--owner", owner])
    XCTAssertEqual(fakeHosts.syncs.last?.1, .remove)
    XCTAssertEqual(fakeHosts.syncs.last?.2, .app(owner))
    XCTAssertEqual(installer.choice, .notOffered)
    XCTAssertFalse(Defaults[keys.onMac])
    XCTAssertEqual(Defaults[keys.hosts], [], "unmarked once removed")

    // The key's observation reports the same change: it's handled once.
    installer.labChanged(to: false)
    await settle(installer)
    XCTAssertEqual(teardowns, 1)
    XCTAssertEqual(cli.actions.count, 4)

    lab.set(true)
    installer.labChanged(to: true)
    await settle(installer)
    XCTAssertEqual(cli.actions.count, 4, "on again installs nothing")
    XCTAssertEqual(installer.offerContent, .offer)
  }

  /// Agents turned off while the app wasn't running: the launch removes this app's want.
  func testALaunchWithAgentsOffAndHooksInstalledRemovesThem() async {
    Defaults[keys.choice] = .installed
    Defaults[keys.onMac] = true
    let installer = installer()
    installer.labChanged(to: false)
    await settle(installer)
    XCTAssertEqual(cli.actions, ["remove --owner", "status"])
    XCTAssertEqual(installer.choice, .notOffered)
    XCTAssertTrue(fakeHosts.syncs.isEmpty, "each host reconciles at its connect")
  }

  func testALaunchWithAgentsOnAndHooksInstalledKeepsThemInstalled() async {
    lab.set(true)
    Defaults[keys.choice] = .installed
    let installer = installer()
    installer.labChanged(to: true)
    await settle(installer)
    XCTAssertEqual(cli.actions, ["install --owner", "status"])
  }

  /// A process with no home of its own (a hosted unit run) runs nothing and marks nothing.
  func testWithNoHomeNothingRuns() async {
    lab.set(true)
    let installer = installer(home: nil)
    installer.install()
    await settle(installer)
    XCTAssertTrue(cli.arguments.isEmpty)
    XCTAssertFalse(Defaults[keys.onMac])
  }

  func testAnotherAppsWantIsSaid() async {
    lab.set(true)
    cli.owners = [owner, "com.developwithstyle.workroom.nightly"]
    let installer = installer()
    installer.refresh()
    await settle(installer)
    XCTAssertEqual(installer.otherOwners, ["com.developwithstyle.workroom.nightly"])
  }

  // MARK: - Hosts

  func testEachHostsPlanFollowsTheRule() {
    let installer = installer()
    XCTAssertEqual(
      installer.hostPlan(for: hostA), .init(policy: .remove, owner: .app(owner)),
      "not installed: this app's want is removed, which does nothing where there is none")
    lab.set(true)
    XCTAssertEqual(installer.hostPlan(for: hostA), .init(policy: .remove, owner: .app(owner)))
    Defaults[keys.choice] = .installed
    let installed = AgentHooksInstaller(
      lab: lab, keys: keys, home: "/h", owner: owner, runner: { _, _, _ in .init(profiles: []) },
      hosts: fakeHosts.hosts())
    XCTAssertEqual(
      installed.beginHostSync(for: hostA), .init(policy: .install, owner: .app(owner)))
    XCTAssertEqual(Defaults[keys.hosts], [hostA], "marked as it starts")
    Defaults[keys.removeEverywhere] = [hostA]
    XCTAssertEqual(installed.hostPlan(for: hostA), .init(policy: .remove, owner: .everyone))
  }

  /// A test process's hosts are real ones: the installer the app makes there leaves them alone.
  func testATestProcessLeavesEveryHostAlone() {
    XCTAssertEqual(AgentHooksInstaller.hostPlan(for: hostA), .leave)
    XCTAssertEqual(AgentHooksInstaller.beginHostSync(for: hostA), .leave)
  }

  /// After Remove, a host config records that wasn't connected waits for its next connect, and
  /// nothing is left for another Remove to do; a host config no longer records doesn't count.
  func testAfterRemoveNothingIsLeftToRemoveAndUnconnectedHostsWait() async {
    lab.set(true)
    fakeHosts.recorded = [hostA]
    let installer = installer()
    installer.install()
    await settle(installer)
    XCTAssertTrue(installer.hasSomethingToRemove)
    _ = installer.beginHostSync(for: hostA)
    XCTAssertEqual(Defaults[keys.hosts], [hostA])

    installer.removeEverywhere()
    await settle(installer)
    XCTAssertFalse(installer.hasSomethingToRemove, "Remove has nothing more to do")
    XCTAssertEqual(installer.hostsAwaitingRemoval, 1)

    fakeHosts.recorded = []
    XCTAssertEqual(installer.hostsAwaitingRemoval, 0, "its workroom is gone")
  }

  /// A host's failure is said in Labs, except the routine removal on a host this app never
  /// installed on (a kept older daemon without `agent-hooks`), which is only logged.
  func testAHostsFailureIsSaidUnlessItNeverHadThem() {
    let installer = installer()
    let own = AgentHooksInstaller.HostPlan(policy: .remove, owner: .app(owner))
    installer.hostSynced(hostA, plan: own, result: .failed("unknown command: agent-hooks"))
    XCTAssertNil(installer.notice, "never installed there: logged only")

    Defaults[keys.hosts] = [hostA]
    installer.hostSynced(hostA, plan: own, result: .failed("unknown command: agent-hooks"))
    XCTAssertEqual(
      installer.notice,
      "Workroom's hooks couldn't be removed from a remote host yet: unknown command: agent-hooks")
    XCTAssertEqual(Defaults[keys.hosts], [hostA], "kept for the next connect")

    installer.hostSynced(hostA, plan: own, result: .done([]))
    XCTAssertNil(installer.notice)
    XCTAssertEqual(Defaults[keys.hosts], [], "removed, unmarked")

    let install = AgentHooksInstaller.HostPlan(policy: .install, owner: .app(owner))
    installer.hostSynced(
      hostB, plan: install,
      result: .done([.init(agent: "codex", path: "/root/.codex", state: "failed", message: "x")]))
    XCTAssertEqual(installer.notice, "On a remote host, Codex's hooks couldn't be installed: x")
  }

  /// A host's removal that kept a profile (its program not found there) isn't done: the host
  /// stays marked and due Remove everywhere, and Labs says why.
  func testAHostsRemovalThatKeptAProfileIsNotDone() {
    let installer = installer()
    Defaults[keys.hosts] = [hostA]
    Defaults[keys.removeEverywhere] = [hostA]
    let everyone = AgentHooksInstaller.HostPlan(policy: .remove, owner: .everyone)
    installer.hostSynced(
      hostA, plan: everyone,
      result: .done([
        .init(agent: "codex", path: "/root/.codex", state: "program-missing", kept: true)
      ]))
    XCTAssertEqual(Defaults[keys.hosts], [hostA])
    XCTAssertEqual(Defaults[keys.removeEverywhere], [hostA])
    XCTAssertEqual(
      installer.notice,
      "Workroom didn't find Codex on a remote host, so its hooks may still be installed in "
        + "/root/.codex. Workroom tries again the next time it connects, or when you click Remove.")

    installer.hostSynced(hostA, plan: everyone, result: .done([]))
    XCTAssertEqual(Defaults[keys.removeEverywhere], [], "a removal that reached it is done")
    XCTAssertNil(installer.notice)
  }

  // MARK: - A removal that couldn't reach a profile

  /// Remove everywhere whose CLI kept a profile it couldn't reach (Codex not found, its folder
  /// still there) isn't done here: this Mac stays due it, Remove stays, and Labs says why, past a
  /// `status` too; once a removal reaches it, it's done.
  func testARemoveEverywhereThatKeptAProfileIsNotDone() async {
    lab.set(true)
    let installer = installer()
    installer.install()
    await settle(installer)
    cli.keeping = ["codex"]

    installer.removeEverywhere()
    await settle(installer)
    XCTAssertEqual(Defaults[keys.removeEverywhere], [.local], "still due")
    XCTAssertTrue(Defaults[keys.onMac], "still marked")
    XCTAssertTrue(installer.hasSomethingToRemove, "Remove stays")
    let said =
      "Workroom didn't find Codex on this Mac, so its hooks may still be installed in /h/.codex. "
      + "Workroom tries again the next time it opens, or when you click Remove."
    XCTAssertEqual(installer.notice, said)

    installer.refresh()
    await settle(installer)
    XCTAssertEqual(installer.notice, said, "a status can't tell, so it stays said")

    cli.keeping = []
    installer.removeEverywhere()
    await settle(installer)
    XCTAssertEqual(Defaults[keys.removeEverywhere], [])
    XCTAssertFalse(Defaults[keys.onMac])
    XCTAssertNil(installer.notice)
    XCTAssertFalse(installer.hasSomethingToRemove)
  }

  /// Turning Agents off whose removal kept a profile leaves this Mac marked, so the next launch
  /// tries again.
  func testTurningOffWhenTheRemovalKeptAProfileKeepsThisMacMarked() async {
    lab.set(true)
    let installer = installer()
    installer.labChanged(to: true)
    installer.install()
    await settle(installer)
    cli.keeping = ["claude"]
    installer.confirmTurnOff()
    await settle(installer)
    XCTAssertTrue(Defaults[keys.onMac])
    XCTAssertTrue(installer.hasSomethingToRemove)
    XCTAssertEqual(installer.unreached.map(\.agent), [.claude])

    cli.keeping = []
    let relaunched = self.installer()
    relaunched.labChanged(to: false)
    await settle(relaunched)
    XCTAssertEqual(cli.actions.suffix(2), ["remove --owner", "status"])
    XCTAssertFalse(Defaults[keys.onMac], "reached: done")
  }

  // MARK: - Owners

  /// Every Dev build is one owner; stable and Nightly keep their own.
  func testEveryDevBuildIsOneOwner() {
    typealias I = AgentHooksInstaller
    XCTAssertEqual(I.owner(forBundleID: "com.developwithstyle.workroom.dev"), I.devOwner)
    XCTAssertEqual(I.owner(forBundleID: "com.developwithstyle.workroom.dev.sage-perch"), I.devOwner)
    XCTAssertEqual(
      I.owner(forBundleID: "com.developwithstyle.workroom"), "com.developwithstyle.workroom")
    XCTAssertEqual(
      I.owner(forBundleID: "com.developwithstyle.workroom.nightly"),
      "com.developwithstyle.workroom.nightly")
    XCTAssertEqual(
      I.owner(forBundleID: "com.developwithstyle.workroom.devtools"),
      "com.developwithstyle.workroom.devtools", "only the Dev id and its own prefix")
    XCTAssertEqual(I.owner(forBundleID: nil), "workroom-app")
    XCTAssertEqual(I.devOwner, "com.developwithstyle.workroom.dev")
  }

  /// The turn-off confirmation removes the hooks only when no one else here uses them, and names
  /// who does.
  func testTurningOffSaysWhoStillUsesTheHooks() {
    typealias L = LabsSettingsPane
    XCTAssertEqual(L.turnOffTitle(otherOwners: []), "Turn off Agents and remove its hooks?")
    XCTAssertTrue(L.turnOffMessage(otherOwners: []).hasPrefix("Workroom's hooks for Claude Code"))

    let nightly = ["com.developwithstyle.workroom.nightly"]
    XCTAssertEqual(L.turnOffTitle(otherOwners: nightly), "Turn off Agents?")
    XCTAssertEqual(
      L.turnOffMessage(otherOwners: nightly),
      "Workroom Nightly uses Workroom's hooks for Claude Code, Codex, Pi and Oh My Pi on this "
        + "Mac too, so they stay installed here for it. On each host, they're removed unless "
        + "another app still uses them there. To remove them for every app, cancel and click "
        + "Remove under Agents. Any request waiting for your answer goes back to its terminal.")

    let message = L.turnOffMessage(otherOwners: [
      "cli", "com.developwithstyle.workroom.dev.a", "com.developwithstyle.workroom.dev.b",
    ])
    XCTAssertTrue(
      message.hasPrefix(
        "A terminal's workroom agent-hooks install and Workroom Dev use Workroom's hooks"),
      message)
    XCTAssertTrue(message.contains("stay installed here for them"))
    XCTAssertEqual(
      AgentsLabDetail.otherAppsNote(nightly),
      "Workroom Nightly uses them on this Mac too, so they stay for it when Agents is off here. "
        + "Remove takes them away for every app.")
    XCTAssertNil(AgentsLabDetail.otherAppsNote([]))
  }

  // MARK: - Host marks and names

  /// Connects to many hosts at once each mark theirs, off the main actor: none is lost, and each
  /// new mark is told, so Labs follows.
  func testConcurrentConnectsKeepEveryHostsMark() async {
    lab.set(true)
    Defaults[keys.choice] = .installed
    let keys = self.keys!
    let owner = self.owner
    let hosts = (0..<64).map { _ in HostID.remote(UUID()) }
    let told = Counter()
    await withTaskGroup(of: Void.self) { group in
      for host in hosts {
        group.addTask {
          _ = AgentHooksInstaller.beginHostSync(
            for: host, keys: keys, owner: owner, enabled: true, marked: { told.add() })
        }
      }
    }
    XCTAssertEqual(Set(Defaults[keys.hosts]), Set(hosts))
    XCTAssertEqual(told.value, 64)

    _ = AgentHooksInstaller.beginHostSync(
      for: hosts[0], keys: keys, owner: owner, enabled: true, marked: { told.add() })
    XCTAssertEqual(told.value, 64, "already marked: nothing new to tell")
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
  }

  /// A host's failure names the host as the person knows it.
  func testAHostsFailureNamesTheHost() {
    fakeHosts.names = [hostA: "joel@devbox", hostB: "api-fix's host"]
    let installer = installer()
    let install = AgentHooksInstaller.HostPlan(policy: .install, owner: .app(owner))
    installer.hostSynced(hostA, plan: install, result: .failed("unknown command: agent-hooks"))
    XCTAssertEqual(
      installer.notice,
      "Workroom's hooks couldn't be installed on joel@devbox: unknown command: agent-hooks")
    installer.hostSynced(
      hostB, plan: install,
      result: .done([.init(agent: "codex", path: "/root/.codex", state: "failed", message: "x")]))
    XCTAssertEqual(
      installer.notice?.components(separatedBy: "\n").last,
      "On api-fix's host, Codex's hooks couldn't be installed: x")
  }
}
