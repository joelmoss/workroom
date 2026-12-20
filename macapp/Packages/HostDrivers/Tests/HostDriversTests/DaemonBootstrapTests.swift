import DaemonConnection
import WorkroomDomain
import WorkroomSystem
import XCTest

@testable import HostDrivers

/// The app's half of the daemon bootstrap (#231), against a driver whose host is a local `sh`
/// answering as the far-side scripts would. What the scripts themselves do on a Linux host is the
/// fixture's to prove (`RemoteHostIntegrationTests`, and the Rust `over_ssh_*` tests in CI). The
/// scripts are read from the checkout (`scripts`), as the app reads them from its bundle; that the
/// bundle holds them is the app's `DaemonBootstrapBundleTests`.
final class DaemonBootstrapTests: XCTestCase {
  /// A driver whose `exec` runs a local shell that swallows stdin and prints a canned answer.
  private class StubDriver: HostDriver, @unchecked Sendable {
    struct Answer {
      let output: String
      var status: Int32 = 0
    }
    private let lock = NSLock()
    private var answers: [Answer]
    private(set) var commands: [String] = []
    /// Where `openStream` connects, or nil for one that throws.
    var streamSocket: String?
    var startsDaemon = false

    init(_ answers: [Answer]) { self.answers = answers }

    func create() async throws -> HostID { throw HostDriverError.notImplemented("create") }
    func destroy(_ host: HostID) async throws { throw HostDriverError.notImplemented("destroy") }
    func openStream(to host: HostID) async throws -> HostStream {
      guard let streamSocket else { throw HostDriverError.notImplemented("openStream") }
      return try HostStream.spawn(
        URL(fileURLWithPath: "/usr/bin/nc"), ["-U", streamSocket], environment: [:],
        handshakeTimeout: 5, purpose: .connection)
    }

    func exec(_ command: String, on host: HostID) async throws -> HostStream {
      let answer = lock.withLock {
        commands.append(command)
        return answers.isEmpty ? Answer(output: "", status: 1) : answers.removeFirst()
      }
      return try HostStream.spawn(
        URL(fileURLWithPath: "/bin/sh"),
        [
          "-c", "cat > /dev/null; printf '%s' \"$1\"; exit \"$2\"", "stub", answer.output,
          String(answer.status),
        ],
        environment: [:], handshakeTimeout: 5, purpose: .exchange)
    }
  }

  /// A container's driver (#308): it places the daemon itself, and logs what it placed and settled.
  private final class PlacingStub: StubDriver, DaemonPlacingDriver, @unchecked Sendable {
    let staged: Bool
    private(set) var placed: [URL] = []
    private(set) var settled: [(path: String, keep: Bool)] = []

    init(_ answers: [Answer], staged: Bool = true) {
      self.staged = staged
      super.init(answers)
    }

    func daemonPath(on host: HostID) -> String? { "/.workroom/bin/workroomd" }
    func placeDaemon(_ binary: URL, on host: HostID) async throws -> (path: String, staged: Bool) {
      placed.append(binary)
      return staged ? ("/.workroom/bin/workroomd.new.1", true) : ("/.workroom/bin/workroomd", false)
    }
    func settleDaemon(_ staged: String, keep: Bool, on host: HostID) async throws {
      settled.append((staged, keep))
    }
  }

  private let host = HostID.remote(UUID())
  private let socket = "/run/workroom/workroomd.sock"
  private var agentFile: URL!
  private var digest = ""

  override func setUpWithError() throws {
    try super.setUpWithError()
    agentFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      "workroomd-linux-\(UUID().uuidString.prefix(8))")
    try Data("not really an ELF\n".utf8).write(to: agentFile)
    digest = try DaemonBootstrap.digest(of: agentFile)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: agentFile)
    try super.tearDownWithError()
  }

  private func bundled(_ architecture: String) -> URL? {
    architecture == "aarch64" ? agentFile : nil
  }

  /// The far-side scripts in this checkout, `macapp/Resources/daemon-bootstrap`, which the app
  /// bundles. The stubs answer in their place, so only their being found matters here.
  private static let scripts = checkoutScripts(in: "daemon-bootstrap")

  /// The bootstrap with no Ghostty resource set, so each stub answers the daemon's exchanges only;
  /// the set's own tests pass one.
  private func ensure(
    _ driver: StubDriver, daemon: ((String) -> URL?)? = nil, handOff: Bool = true,
    resources: URL? = nil, workroomSkill: DaemonBootstrap.WorkroomSkillPolicy = .leave
  ) async throws -> DaemonBootstrap.Outcome {
    try await DaemonBootstrap.ensure(
      host: host, driver: driver, socket: socket, daemon: daemon ?? bundled(_:), handOff: handOff,
      resources: resources, scripts: Self.scripts, workroomSkill: workroomSkill)
  }

  /// What `workroom skill --json` prints, after a line a login's startup printed.
  private func skillAnswer(_ states: [(String, String)]) -> StubDriver.Answer {
    let skills = states.map { "{\"agent\":\"\($0.0)\",\"path\":\"/h\",\"state\":\"\($0.1)\"}" }
    return .init(
      output: "Welcome to the host\n{\"ok\":true,\"schema_version\":1,\"cli_version\":\"dev\","
        + "\"command\":\"skill\",\"skills\":[\(skills.joined(separator: ","))]}\n")
  }

  /// The Workroom skill (#697) on a host whose daemon is current: on, the host's own binary
  /// installs it once the daemon is in place, with the host's login environment; left alone (a
  /// build that never had it on), nothing more runs, a Workroom skill there or not; turned off, it
  /// is removed, but only where the probe found Workroom's record, so a removal costs no exec
  /// where there is nothing to remove.
  func testTheWorkroomSkillIsInstalledOnlyWhenOnAndRemovedOnlyWhereFound() async throws {
    let found = StubDriver.Answer(
      output: "WRB host Linux aarch64\nWRB skill yes\nWRB installed \(digest)\n"
        + "WRB hand-off 0 current\n")
    let notFound = probe(installed: digest, handOff: "0 current")
    let binary = DaemonInstall.binary(besideSocket: socket)

    var driver = StubDriver([found])
    var outcome = try await ensure(driver)
    XCTAssertEqual(outcome.daemon, .current)
    XCTAssertTrue(outcome.skillFound)
    XCTAssertNil(outcome.workroomSkill)
    XCTAssertEqual(driver.commands.count, 1, "left alone, only the probe runs")

    driver = StubDriver([notFound, skillAnswer([("claude", "installed"), ("codex", "no-agent")])])
    outcome = try await ensure(driver, workroomSkill: .install)
    XCTAssertEqual(outcome.daemon, .current)
    XCTAssertEqual(outcome.workroomSkill?.summary, "claude installed, codex no-agent")
    XCTAssertEqual(driver.commands.count, 2)
    XCTAssertEqual(
      driver.commands[1], "'\(binary)' 'skill' 'install' '--login-environment' '--json'")

    driver = StubDriver([notFound])
    outcome = try await ensure(driver, workroomSkill: .remove)
    XCTAssertNil(outcome.workroomSkill)
    XCTAssertEqual(driver.commands.count, 1, "nothing of Workroom's to remove")

    driver = StubDriver([found, skillAnswer([("claude", "removed"), ("codex", "absent")])])
    outcome = try await ensure(driver, workroomSkill: .remove)
    XCTAssertEqual(outcome.workroomSkill?.summary, "claude removed, codex absent")
    XCTAssertEqual(
      driver.commands[1], "'\(binary)' 'skill' 'remove' '--login-environment' '--json'")
  }

  /// Claude Code's resume hook (#828) on a host: installed and removed by the host's own binary,
  /// with the host's login environment, each profile's state read from `profiles`; left alone,
  /// nothing runs; a daemon from before `resume-hook` is reported, not thrown.
  func testTheResumeHookIsSyncedByTheHostsOwnBinary() async throws {
    let binary = DaemonInstall.binary(besideSocket: socket)
    let answer = StubDriver.Answer(
      output: "Welcome to the host\n{\"ok\":true,\"schema_version\":1,\"cli_version\":\"dev\","
        + "\"command\":\"resume-hook install\",\"profiles\":[{\"agent\":\"claude\","
        + "\"path\":\"/h/.claude/settings.json\",\"state\":\"installed\"}]}\n")
    var driver = StubDriver([answer])
    var result = await DaemonBootstrap.syncResumeHook(
      .install, host: host, driver: driver, socket: socket)
    XCTAssertEqual(result?.summary, "claude installed")
    XCTAssertEqual(
      driver.commands, ["'\(binary)' 'resume-hook' 'install' '--login-environment' '--json'"])

    driver = StubDriver([answer])
    result = await DaemonBootstrap.syncResumeHook(
      .remove, host: host, driver: driver, socket: socket)
    XCTAssertEqual(
      driver.commands, ["'\(binary)' 'resume-hook' 'remove' '--login-environment' '--json'"])

    driver = StubDriver([])
    result = await DaemonBootstrap.syncResumeHook(
      .leave, host: host, driver: driver, socket: socket)
    XCTAssertNil(result)
    XCTAssertEqual(driver.commands, [])

    driver = StubDriver([.init(output: "Error: unknown command", status: 1)])
    result = await DaemonBootstrap.syncResumeHook(
      .install, host: host, driver: driver, socket: socket)
    XCTAssertEqual(result, .failed("Error: unknown command"))
  }

  /// The Agents hooks plugin (#768, #769) on a host: installed and removed by the host's own
  /// binary, with the host's login environment, each Claude profile's and Codex home's state read
  /// from `profiles`; left alone (the default), nothing runs; a daemon from before `agent-hooks`
  /// is reported, not thrown.
  func testTheAgentHooksAreSyncedByTheHostsOwnBinary() async throws {
    let binary = DaemonInstall.binary(besideSocket: socket)
    let answer = StubDriver.Answer(
      output: "Welcome to the host\n{\"ok\":true,\"schema_version\":1,\"cli_version\":\"dev\","
        + "\"command\":\"agent-hooks install\",\"folder\":\"/h/.local/share/workroom/agent-plugin\","
        + "\"profiles\":[{\"agent\":\"claude\",\"path\":\"/h/.claude\",\"state\":\"installed\","
        + "\"changed\":true},{\"agent\":\"codex\",\"path\":\"/h/.codex\","
        + "\"state\":\"program-missing\",\"changed\":false,"
        + "\"message\":\"`codex` isn't on PATH\"}]}\n")
    let app = DaemonBootstrap.AgentHooksOwner.app("com.example.nightly")
    var driver = StubDriver([answer])
    var result = await DaemonBootstrap.syncAgentHooks(
      .install, owner: app, host: host, driver: driver, socket: socket)
    XCTAssertEqual(result?.summary, "claude installed, codex program-missing")
    if case .done(let entries) = result {
      XCTAssertEqual(entries.last?.message, "`codex` isn't on PATH")
    } else {
      XCTFail("expected entries, got \(String(describing: result))")
    }
    XCTAssertEqual(
      driver.commands,
      [
        "'\(binary)' 'agent-hooks' 'install' '--owner' 'com.example.nightly'"
          + " '--login-environment' '--json'"
      ])

    // A removal for this app takes only its own want away; nothing there answers no entries.
    let kept = StubDriver.Answer(
      output: "{\"ok\":true,\"command\":\"agent-hooks remove\",\"folder\":\"/h/f\","
        + "\"profiles\":[],\"owners\":[\"com.example.stable\"]}\n")
    driver = StubDriver([kept])
    result = await DaemonBootstrap.syncAgentHooks(
      .remove, owner: app, host: host, driver: driver, socket: socket)
    XCTAssertEqual(result, .done([]))
    XCTAssertEqual(result?.summary, "nothing to do")
    XCTAssertEqual(
      driver.commands,
      [
        "'\(binary)' 'agent-hooks' 'remove' '--owner' 'com.example.nightly'"
          + " '--login-environment' '--json'"
      ])

    // Remove everywhere.
    driver = StubDriver([answer])
    result = await DaemonBootstrap.syncAgentHooks(
      .remove, owner: .everyone, host: host, driver: driver, socket: socket)
    XCTAssertEqual(
      driver.commands,
      ["'\(binary)' 'agent-hooks' 'remove' '--all' '--login-environment' '--json'"])

    driver = StubDriver([])
    result = await DaemonBootstrap.syncAgentHooks(
      .leave, host: host, driver: driver, socket: socket)
    XCTAssertNil(result)
    XCTAssertEqual(driver.commands, [])

    let unsupported = "Error: unknown command \"agent-hooks\" for \"workroom\""
    driver = StubDriver([.init(output: unsupported, status: 2), .init(output: "", status: 1)])
    result = await DaemonBootstrap.syncAgentHooks(
      .install, owner: .everyone, host: host, driver: driver, socket: socket)
    XCTAssertEqual(result, .failed(unsupported))
    XCTAssertEqual(
      driver.commands, ["'\(binary)' 'agent-hooks' 'install' '--login-environment' '--json'"])
    result = await DaemonBootstrap.syncAgentHooks(
      .install, owner: app, host: host, driver: driver, socket: socket)
    XCTAssertEqual(result, .failed("agent-hooks exited 1"))

    // A removal says which profiles it kept, and only those.
    let removed =
      #"{"ok":true,"profiles":[{"agent":"claude","path":"/r/.claude","state":"removed"},"#
      + #"{"agent":"codex","path":"/r/.codex","state":"program-missing","kept":true}]}"#
    result = await DaemonBootstrap.syncAgentHooks(
      .remove, owner: app, host: host, driver: StubDriver([.init(output: removed)]), socket: socket)
    XCTAssertEqual(
      result,
      .done([
        .init(agent: "claude", path: "/r/.claude", state: "removed"),
        .init(agent: "codex", path: "/r/.codex", state: "program-missing", kept: true),
      ]))
  }

  /// `connect` never waits on the skill: it connects, then syncs it in a task of its own and says
  /// how it went. The stub's stream refuses, so a sync that ran first would show as a command
  /// before the failure.
  func testConnectSyncsTheSkillOnlyOnceConnected() async throws {
    let driver = StubDriver([
      probe(installed: digest, handOff: "0 current"),
      skillAnswer([("claude", "installed"), ("codex", "no-agent")]),
    ])
    do {
      _ = try await DaemonBootstrap.connect(
        host: host, driver: driver, socket: socket, daemon: bundled(_:), handOff: true,
        resources: nil, scripts: Self.scripts, workroomSkill: .install)
      XCTFail("the stub's openStream answered")
    } catch HostDriverError.notImplemented {}
    XCTAssertEqual(driver.commands.count, 1, "no connection, no sync")
  }

  /// A host daemon kept from before `skill` refuses the command: reported, and the connect
  /// goes on. So does an exchange that fails outright.
  func testAHostBinaryWithoutWorkroomSkillIsReportedNotFailed() async throws {
    let driver = StubDriver([
      probe(installed: digest, handOff: "0 current"),
      .init(output: "Error: unknown command \"skill\" for \"workroom\"\n", status: 1),
    ])
    let outcome = try await ensure(driver, workroomSkill: .install)
    XCTAssertEqual(outcome.daemon, .current)
    XCTAssertEqual(
      outcome.workroomSkill, .failed("Error: unknown command \"skill\" for \"workroom\""))
    let empty = await DaemonBootstrap.syncWorkroomSkill(
      .install, found: false, host: host, driver: StubDriver([.init(output: "")]), socket: socket)
    XCTAssertEqual(empty, .failed("skill exited 0"))
  }

  func testInstallersRejectWrongOrMalformedReplies() async {
    let profiles = #"{"ok":true,"profiles":[]}"#
    let skills = #"{"ok":true,"skills":[]}"#
    let malformed = #"{"ok":true,"profiles":["#
    let driver = StubDriver([
      .init(output: profiles), .init(output: skills), .init(output: malformed),
      .init(output: profiles, status: 1),
    ])
    let skill = await DaemonBootstrap.syncWorkroomSkill(
      .install, found: false, host: host, driver: driver, socket: socket)
    XCTAssertEqual(skill, .failed(profiles))
    let resume = await DaemonBootstrap.syncResumeHook(
      .remove, host: host, driver: driver, socket: socket)
    XCTAssertEqual(resume, .failed(skills))
    let hooks = await DaemonBootstrap.syncAgentHooks(
      .install, host: host, driver: driver, socket: socket)
    XCTAssertEqual(hooks, .failed(malformed))
    let unsuccessful = await DaemonBootstrap.syncResumeHook(
      .install, host: host, driver: driver, socket: socket)
    XCTAssertEqual(unsuccessful, .failed(profiles))
  }

  /// A container's skill is installed by its placed daemon, at the entrypoint.
  func testAContainersWorkroomSkillIsInstalledByItsPlacedDaemon() async throws {
    let driver = PlacingStub([
      probe(installed: digest, handOff: "0 current"),
      skillAnswer([("claude", "current"), ("codex", "current")]),
    ])
    let outcome = try await ensure(driver, workroomSkill: .install)
    XCTAssertEqual(outcome.workroomSkill?.summary, "claude current, codex current")
    XCTAssertEqual(
      driver.commands.last,
      "'/.workroom/bin/workroomd' 'skill' 'install' '--login-environment' '--json'")
  }

  private func probe(installed: String, handOff: String) -> StubDriver.Answer {
    .init(output: "WRB host Linux aarch64\nWRB installed \(installed)\nWRB hand-off \(handOff)\n")
  }

  /// A container holding another build (#308): its driver stages this one, placed.sh checks it
  /// runs and hands off to it, and only then is it moved into place; the probe looked at the
  /// entrypoint, and nothing crossed the exec.
  func testAContainerHoldingAnotherBuildHasThisOnePlacedAndHandedOff() async throws {
    let driver = PlacingStub([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "WRB outcome handed-off\n"),
    ])
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome, .init(architecture: "aarch64", pushed: true, daemon: .handedOff))
    XCTAssertTrue(driver.commands[0].contains("'probe' '/.workroom/bin/workroomd' "))
    XCTAssertEqual(driver.placed, [agentFile])
    XCTAssertTrue(
      driver.commands[1].hasSuffix(
        "'placed' '/.workroom/bin/workroomd.new.1' '/run/workroom/workroomd.sock' '1'"),
      driver.commands[1])
    XCTAssertEqual(driver.settled.map(\.path), ["/.workroom/bin/workroomd.new.1"])
    XCTAssertEqual(driver.settled.map(\.keep), [true])
  }

  /// A staged daemon the running one refused, or that doesn't run, is removed, and the running one
  /// kept; one placed in place (Apple's mount) has nothing to settle. An image without sha256sum
  /// can't be compared with, so it is placed again rather than left as it is.
  func testAContainersRefusedDaemonIsRemovedAndAnUnhashableOneIsPlaced() async throws {
    let refused = PlacingStub([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "WRB outcome refused sessions are busy\n", status: 1),
    ])
    let kept = try await ensure(refused)
    XCTAssertEqual(kept.daemon, .keptOlder("refused: sessions are busy"))
    XCTAssertEqual(refused.settled.map(\.keep), [false])

    let broken = PlacingStub([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "WRB outcome does-not-run\n", status: 1),
    ])
    let old = try await ensure(broken)
    XCTAssertEqual(
      old.daemon, .keptOlder("the install failed: the bundled daemon does not run on this host"))
    XCTAssertEqual(broken.settled.map(\.keep), [false])

    let mounted = PlacingStub(
      [probe(installed: "unknown", handOff: "none"), .init(output: "WRB outcome current\n")],
      staged: false)
    let current = try await ensure(mounted)
    XCTAssertEqual(current, .init(architecture: "aarch64", pushed: true, daemon: .current))
    XCTAssertEqual(mounted.placed, [agentFile])
    XCTAssertTrue(mounted.settled.isEmpty)
  }

  /// A container already holding this build is placed nothing: the probe's hand-off settles it.
  func testAContainerHoldingThisBuildIsPlacedNothing() async throws {
    let driver = PlacingStub([probe(installed: digest, handOff: "0 current")])
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome, .init(architecture: "aarch64", pushed: false, daemon: .current))
    XCTAssertTrue(driver.placed.isEmpty)
    XCTAssertEqual(driver.commands.count, 1)
  }

  func testAHostWithNoDaemonGetsOneInstalledAndTheSupervisorStartsIt() async throws {
    let driver = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "WRB outcome installed\nWRB serving yes\n"),
    ])
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome, .init(architecture: "aarch64", pushed: true, daemon: .installed))
    XCTAssertEqual(driver.commands.count, 2)
    // The probe carries the bundled digest per architecture, `-` for one this build lacks, and
    // where the Ghostty resource set goes.
    XCTAssertTrue(driver.commands[0].contains("'probe' '/run/workroom/workroomd' "))
    XCTAssertTrue(
      driver.commands[0].hasSuffix("'1' '\(digest)' '-' '/run/workroom/ghostty'"),
      driver.commands[0])
    // The install carries the digest, for the host to check what arrived against.
    XCTAssertTrue(driver.commands[1].contains("'install' '/run/workroom/workroomd' "))
    XCTAssertTrue(driver.commands[1].hasSuffix("'1' '\(digest)'"), driver.commands[1])
  }

  /// A host holding this build with nothing listening (the supervisor's to start, as after a
  /// reboot), or with hand-off off, is pushed nothing either.
  func testAHostHoldingThisBuildWithNoDaemonListeningIsPushedNothing() async throws {
    let idle = StubDriver([probe(installed: digest, handOff: "no-socket")])
    let outcome = try await ensure(idle)
    XCTAssertEqual(outcome, .init(architecture: "aarch64", pushed: false, daemon: .installed))
    let off = StubDriver([probe(installed: digest, handOff: "off")])
    let kept = try await ensure(off, handOff: false)
    XCTAssertEqual(
      kept, .init(architecture: "aarch64", pushed: false, daemon: .keptOlder("hand-off is off")))
    XCTAssertTrue(off.commands[0].contains(" '0' '\(digest)'"), off.commands[0])
  }

  func testAnSSHHostRestartsForBothMissingAndStaleSockets() async throws {
    for handOff in ["no-socket", "92 error: no daemon listening on /s"] {
      let driver = StubDriver([
        probe(installed: digest, handOff: handOff),
        .init(output: "WRB started 42\nWRB serving yes\n"),
        .init(output: ""),
      ])
      driver.startsDaemon = true
      let outcome = try await ensure(driver)
      XCTAssertEqual(outcome.daemon, .installed)
      XCTAssertEqual(outcome.startedPID, 42)
      XCTAssertFalse(outcome.pushed)
      XCTAssertEqual(driver.commands.count, 3)
      XCTAssertTrue(
        driver.commands[1].hasSuffix(
          "'start' '/run/workroom/workroomd' '/run/workroom/workroomd.sock' '/run/workroom/screens' 'never'"
        ),
        driver.commands[1])
      XCTAssertEqual(
        driver.commands[2],
        "'/run/workroom/workroomd' 'list' '--socket' '/run/workroom/workroomd.sock'")
    }
  }

  func testAnSSHInstallStartsWithoutWaitingForASupervisor() async throws {
    let driver = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "WRB outcome installed\nWRB serving no\n"),
      .init(output: "WRB started 43\nWRB serving yes\n"),
      .init(output: ""),
    ])
    driver.startsDaemon = true
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome.daemon, .installed)
    XCTAssertEqual(outcome.startedPID, 43)
    XCTAssertTrue(outcome.pushed)
    XCTAssertEqual(driver.commands.count, 4)
    XCTAssertTrue(driver.commands[0].hasSuffix("'/run/workroom/ghostty' '1'"))
    XCTAssertTrue(driver.commands[1].hasSuffix("'1' '\(digest)' '1'"))
  }

  func testAnSSHCurrentDaemonIsLeftRunning() async throws {
    let driver = StubDriver([probe(installed: digest, handOff: "0 current")])
    driver.startsDaemon = true
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome.daemon, .current)
    XCTAssertNil(outcome.startedPID)
    XCTAssertEqual(driver.commands.count, 1)
  }

  func testAnOlderAppStartsTheNewerDaemonAlreadyInstalledOnSSH() async throws {
    let daemon = try numberedDaemon(100)
    let driver = StubDriver([
      probe(installed: String(repeating: "0", count: 64), build: 200),
      .init(output: "WRB started 44\nWRB serving yes\n"),
      .init(output: ""),
    ])
    driver.startsDaemon = true
    let outcome = try await ensure(driver, daemon: { $0 == "aarch64" ? daemon : nil })
    XCTAssertEqual(outcome.daemon, .keptNewer("the host runs build 200, newer than this app's 100"))
    XCTAssertEqual(outcome.startedPID, 44)
    XCTAssertFalse(outcome.pushed)
    XCTAssertEqual(driver.commands.count, 3)
    XCTAssertTrue(driver.commands[1].contains("'start' '/run/workroom/workroomd' "))
  }

  /// Linger off on a server whose logind ends a user's processes at logout (#665): the error names
  /// the cause and the step that works, enabling linger, and never suggests changing logind.
  func testAnSSHStartThatDoesNotSurviveLogoutNamesLogindAndLinger() async throws {
    let driver = StubDriver([
      probe(installed: digest, handOff: "no-socket"),
      .init(output: "WRB started 45\nWRB serving yes\n"),
      .init(output: "", status: 92),
    ])
    driver.startsDaemon = true
    do {
      _ = try await ensure(driver)
      XCTFail("a daemon killed when ssh logged out counted as ready")
    } catch DaemonBootstrap.Error.installFailed(let detail) {
      for phrase in [
        "SSH login closed", "KillUserProcesses=yes", "run loginctl enable-linger on the server",
        "ask its administrator", "connect again",
      ] {
        XCTAssertTrue(detail.contains(phrase), "no \(phrase) in: \(detail)")
      }
      XCTAssertFalse(detail.contains("change"), "it suggests changing logind: \(detail)")
    }
    XCTAssertEqual(driver.commands.count, 3, "the survival check is a separate exec")
  }

  /// Linger was already on, but starting the daemon under the user's systemd manager failed and
  /// the start fell back to one that logout ends (#665). Enabling linger would change nothing, so
  /// the error says what failed instead.
  func testAnSSHStartWhoseSystemdStartFailedSaysSoInsteadOfLinger() async throws {
    let driver = StubDriver([
      probe(installed: digest, handOff: "no-socket"),
      .init(
        output: "WRB systemd-run-failed Failed to connect to bus: No medium found\n"
          + "WRB started 46\nWRB serving yes\n"),
      .init(output: "", status: 92),
    ])
    driver.startsDaemon = true
    do {
      _ = try await ensure(driver)
      XCTFail("a daemon killed when ssh logged out counted as ready")
    } catch DaemonBootstrap.Error.installFailed(let detail) {
      for phrase in [
        "SSH login closed",
        "systemd user manager failed: Failed to connect to bus: No medium found",
        "systemctl --user", "connect again",
      ] {
        XCTAssertTrue(detail.contains(phrase), "no \(phrase) in: \(detail)")
      }
      XCTAssertFalse(detail.contains("enable-linger"), "it sends a lingering user to linger")
    }
  }

  /// A systemd start that failed but whose fallback survived is no error: the daemon serves.
  func testAFailedSystemdStartWhoseFallbackSurvivesConnects() async throws {
    let driver = StubDriver([
      probe(installed: digest, handOff: "no-socket"),
      .init(output: "WRB systemd-run-failed no bus\nWRB started 47\nWRB serving yes\n"),
      .init(output: ""),
    ])
    driver.startsDaemon = true
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome.startedPID, 47)
  }

  /// A link that dies mid-push (ssh's own 255, no report) is one failure classified one way,
  /// however far the exchange got: the daemon that is there is kept, and the app connects to it.
  /// A host with nothing running fails instead. So does a probe cut short.
  func testALinkThatDiesMidPushKeepsTheDaemonThatIsThere() async throws {
    let running = StubDriver([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "ssh: connection reset\n", status: 255),
    ])
    let outcome = try await ensure(running)
    XCTAssertTrue(outcome.pushed)
    XCTAssertEqual(outcome.daemon, .keptOlder("the install failed: ssh: connection reset"))

    let empty = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "", status: 255),
    ])
    do {
      _ = try await ensure(empty)
      XCTFail("a host with nothing running counted as connected")
    } catch DaemonBootstrap.Error.transportFailed(let detail) {
      XCTAssertTrue(detail.contains("no answer"), detail)
    }

    let cut = StubDriver([
      .init(output: "WRB host Linux aarch64\nWRB installed \(digest)\n", status: 255)
    ])
    do {
      _ = try await ensure(cut)
      XCTFail("a probe cut short counted as current")
    } catch DaemonBootstrap.Error.transportFailed(let detail) {
      XCTAssertTrue(detail.contains("did not finish"), detail)
    }

    // The push landed (`received`) and the link went during the checks: no outcome line, but the
    // daemon that was there is still there.
    let midCheck = StubDriver([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "WRB received\n", status: 255),
    ])
    let kept = try await ensure(midCheck)
    XCTAssertEqual(kept.daemon, .keptOlder("the install did not finish: WRB received"))
    let midCheckEmpty = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "WRB received\n", status: 255),
    ])
    do {
      _ = try await ensure(midCheckEmpty)
      XCTFail("a host with nothing running counted as connected")
    } catch DaemonBootstrap.Error.installFailed(let detail) {
      XCTAssertEqual(detail, "WRB received")
    }
  }

  /// A host without `sha256sum` cannot be compared with, and the install would refuse the push
  /// for the same reason, so it is not pushed to at all.
  func testAHostThatCannotHashIsNotPushedTo() async throws {
    let driver = StubDriver([probe(installed: "unknown", handOff: "none")])
    let outcome = try await ensure(driver)
    XCTAssertEqual(
      outcome,
      .init(architecture: "aarch64", pushed: false, daemon: .keptOlder("the host has no sha256sum"))
    )
  }

  /// A push that arrived short (a link that died mid-send) is refused by the host's digest check
  /// before anything runs, and the app connects to the daemon that is there.
  func testATruncatedPushIsRefusedAndTheOldDaemonIsKept() async throws {
    let driver = StubDriver([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "WRB outcome truncated \(String(repeating: "1", count: 64))\n", status: 1),
    ])
    let outcome = try await ensure(driver)
    XCTAssertTrue(outcome.pushed)
    XCTAssertEqual(
      outcome.daemon,
      .keptOlder("the install failed: the push arrived incomplete"))
  }

  func testAHostAlreadyHoldingThisBuildIsPushedNothing() async throws {
    let driver = StubDriver([probe(installed: digest, handOff: "0 current")])
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome, .init(architecture: "aarch64", pushed: false, daemon: .current))
    XCTAssertEqual(driver.commands.count, 1)
  }

  func testAHostHoldingAnotherBuildIsPushedThisOneAndHandsOff() async throws {
    let driver = StubDriver([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "WRB outcome handed-off\n"),
    ])
    let outcome = try await ensure(driver)
    XCTAssertEqual(outcome, .init(architecture: "aarch64", pushed: true, daemon: .handedOff))
  }

  /// A bundled daemon with build number `build`, as `handoff::BUILD_MARKER` keeps it in the binary.
  private func numberedDaemon(_ build: UInt64) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "workroomd-linux-\(UUID().uuidString.prefix(8))")
    try Data("ELF bytes\0WORKROOMD-BUILD:\(build);\0more bytes\n".utf8).write(to: url)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func probe(installed: String, build: UInt64) -> StubDriver.Answer {
    .init(
      output:
        "WRB host Linux aarch64\nWRB installed \(installed)\nWRB build \(build)\nWRB hand-off none\n"
    )
  }

  /// Two Macs on different builds would otherwise each replace the host's daemon with their own on
  /// every connect, and the older one would take the newer daemon's services away (#255, D13).
  func testAHostRunningANewerBuildIsKeptAndNotPushedTo() async throws {
    let daemon = try numberedDaemon(100)
    let driver = StubDriver([probe(installed: String(repeating: "0", count: 64), build: 200)])
    let outcome = try await ensure(driver, daemon: { $0 == "aarch64" ? daemon : nil })
    XCTAssertEqual(
      outcome,
      .init(
        architecture: "aarch64", pushed: false,
        daemon: .keptNewer("the host runs build 200, newer than this app's 100")))
    XCTAssertEqual(driver.commands.count, 1, "nothing was pushed")

    // Nor its terminfo and shell integration, which the newer daemon's panes share.
    let withResources = StubDriver([probe(installed: String(repeating: "0", count: 64), build: 200)]
    )
    // A set that is never read: a newer host is not pushed one, so any set's location does. Were it
    // read, this one's missing `CHECKSUMS` would say so in the outcome.
    let kept = try await ensure(
      withResources, daemon: { $0 == "aarch64" ? daemon : nil },
      resources: FileManager.default.temporaryDirectory.appendingPathComponent(
        "wr-set-\(UUID().uuidString.prefix(8))"))
    XCTAssertEqual(kept.resources, .notPushed("the host runs a newer build"))
    XCTAssertEqual(withResources.commands.count, 1, "the resource set was pushed")
  }

  /// An older build, the same build under another hash (a dev build), or a daemon that predates
  /// build numbers is replaced as before.
  func testAHostRunningAnOlderOrUnnumberedBuildIsPushedTo() async throws {
    let daemon = try numberedDaemon(200)
    for answer in [
      probe(installed: String(repeating: "0", count: 64), build: 100),
      probe(installed: String(repeating: "0", count: 64), build: 200),
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
    ] {
      let driver = StubDriver([answer, .init(output: "WRB outcome handed-off\n")])
      let outcome = try await ensure(driver, daemon: { $0 == "aarch64" ? daemon : nil })
      XCTAssertEqual(outcome.daemon, .handedOff, answer.output)
      XCTAssertTrue(outcome.pushed, answer.output)
    }
  }

  func testTheBuildNumberIsReadFromTheBundledDaemonsMarker() {
    XCTAssertEqual(
      DaemonBootstrap.buildNumber(in: Data("x\0WORKROOMD-BUILD:1791188654;\0y".utf8)), 1_791_188_654
    )
    XCTAssertEqual(DaemonBootstrap.buildNumber(in: Data("no marker here".utf8)), 0)
    XCTAssertEqual(DaemonBootstrap.buildNumber(in: Data("WORKROOMD-BUILD:12".utf8)), 0, "cut short")
    XCTAssertEqual(DaemonBootstrap.buildNumber(in: Data("WORKROOMD-BUILD:;".utf8)), 0, "empty")
    // The prefix alone ahead of the marker, as a linked x86_64 daemon once had it (#525).
    XCTAssertEqual(
      DaemonBootstrap.buildNumber(in: Data("WORKROOMD-BUILD:\u{1}e\0x WORKROOMD-BUILD:42;".utf8)),
      42)
  }

  func testTheDaemonBuildIsReadFromTheBundledDaemonsMarker() {
    XCTAssertEqual(
      DaemonBootstrap.daemonBuild(in: Data("x\0WORKROOMD-DAEMON-BUILD:ab12;\0y".utf8)), "ab12")
    XCTAssertNil(DaemonBootstrap.daemonBuild(in: Data("WORKROOMD-BUILD:12;".utf8)))
    XCTAssertNil(DaemonBootstrap.daemonBuild(in: Data("WORKROOMD-DAEMON-BUILD:ab".utf8)))
    XCTAssertEqual(
      DaemonBootstrap.daemonBuild(
        in: Data("WORKROOMD-DAEMON-BUILD:\u{1}\0 WORKROOMD-DAEMON-BUILD:cd34;".utf8)), "cd34")
  }

  func testTheProbeReportsTheInstalledDaemonBuild() throws {
    let base = "WRB host Linux aarch64\nWRB installed abc\nWRB build 7\nWRB hand-off none\n"
    XCTAssertEqual(
      try DaemonBootstrap.parseProbe(base + "WRB daemon-build ab12\n").daemonBuild, "ab12")
    XCTAssertNil(try DaemonBootstrap.parseProbe(base + "WRB daemon-build unknown\n").daemonBuild)
    XCTAssertNil(try DaemonBootstrap.parseProbe(base).daemonBuild)
  }

  /// Refuse rather than kill: a daemon that predates hand-off, or one that refused the new
  /// binary, keeps running, and the outcome says so rather than failing the connect.
  func testAnOlderDaemonThatIsNotReplacedIsReportedNotFailed() async throws {
    let predates = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "WRB outcome kept-older the daemon predates hand-off\n"),
    ])
    let predated = try await ensure(predates)
    XCTAssertEqual(predated.daemon, .keptOlder("the daemon predates hand-off"))

    let refused = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "WRB outcome refused error: cannot restore\n", status: 1),
    ])
    let outcome = try await ensure(refused)
    XCTAssertEqual(outcome.daemon, .keptOlder("refused: error: cannot restore"))
    XCTAssertTrue(outcome.pushed)

    // The probe's own hand-off, against a file that is this build already.
    let probed = StubDriver([probe(installed: digest, handOff: "3 the daemon predates hand-off")])
    let kept = try await ensure(probed)
    XCTAssertEqual(kept.daemon, .keptOlder("the daemon predates hand-off"))
    let handedOff = StubDriver([probe(installed: digest, handOff: "0 handed off")])
    let replaced = try await ensure(handedOff)
    XCTAssertEqual(replaced.daemon, .handedOff)
    let silent = StubDriver([probe(installed: digest, handOff: "92")])
    let unsure = try await ensure(silent)
    XCTAssertEqual(unsure.daemon, .keptOlder("the daemon did not greet"))
  }

  func testABuildWithNoDaemonForTheHostConnectsToWhatIsThereOrSaysSo() async throws {
    let running = StubDriver([probe(installed: String(repeating: "a", count: 64), handOff: "none")])
    let connected = try await ensure(running, daemon: { _ in nil })
    XCTAssertEqual(connected.daemon, .keptOlder("this build has no daemon for aarch64"))
    let empty = StubDriver([probe(installed: "none", handOff: "none")])
    do {
      _ = try await ensure(empty, daemon: { _ in nil })
      XCTFail("connected to a host with nothing to run")
    } catch DaemonBootstrap.Error.noBundledDaemon(let architecture) {
      XCTAssertEqual(architecture, "aarch64")
    }
  }

  func testAHostThatIsNotALinuxThisAppHasADaemonForIsRefused() async throws {
    let mac = StubDriver([.init(output: "WRB host Darwin arm64\nWRB installed none\n")])
    do {
      _ = try await ensure(mac)
      XCTFail("bootstrapped a Mac")
    } catch DaemonBootstrap.Error.unsupportedHost(let host) {
      XCTAssertEqual(host, "Darwin arm64")
    }
  }

  func testAnInstallThatDidNotEndInADaemonFails() async throws {
    let notServing = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "WRB outcome installed\nWRB serving no\n", status: 1),
    ])
    do {
      _ = try await ensure(notServing)
      XCTFail("a daemon nobody started counted as installed")
    } catch DaemonBootstrap.Error.installFailed(let detail) {
      XCTAssertTrue(detail.contains("supervisor"), detail)
    }
    let doesNotRun = StubDriver([
      probe(installed: "none", handOff: "none"),
      .init(output: "WRB outcome does-not-run\n", status: 1),
    ])
    do {
      _ = try await ensure(doesNotRun)
      XCTFail("a binary that does not run counted as installed")
    } catch DaemonBootstrap.Error.installFailed(let detail) {
      XCTAssertTrue(detail.contains("does not run on this host"), detail)
    }
  }

  /// The probe's own hand-off, the answers the tests above leave out: `92` saying nothing listens
  /// is the supervisor's to start, and any other status is a refusal, reported as the daemon said it.
  func testAProbedHandOffThatFoundNothingListeningOrWasRefused() async throws {
    let idle = StubDriver([probe(installed: digest, handOff: "92 error: no daemon listening on /s")]
    )
    let started = try await ensure(idle)
    XCTAssertEqual(started, .init(architecture: "aarch64", pushed: false, daemon: .installed))
    let busy = StubDriver([probe(installed: digest, handOff: "1 busy: a client is attaching")])
    let refused = try await ensure(busy)
    XCTAssertEqual(refused.daemon, .keptOlder("busy: a client is attaching"))
    let silent = StubDriver([probe(installed: digest, handOff: "1")])
    let unsaid = try await ensure(silent)
    XCTAssertEqual(unsaid.daemon, .keptOlder("the hand-off was refused"))
  }

  /// An install whose daemon already ran this build is current; one that could not write, or
  /// could not check what arrived, on a host with nothing running fails, naming why.
  func testAnInstallThatWasCurrentOrCouldNotWriteOnAnEmptyHost() async throws {
    let current = StubDriver([
      probe(installed: String(repeating: "0", count: 64), handOff: "none"),
      .init(output: "WRB received\nWRB outcome current\n"),
    ])
    let outcome = try await ensure(current)
    XCTAssertEqual(outcome, .init(architecture: "aarch64", pushed: true, daemon: .current))
    for (said, why) in [
      ("write-failed", "could not write beside the socket"),
      ("no-sha256sum", "the host has no sha256sum"),
    ] {
      let empty = StubDriver([
        probe(installed: "none", handOff: "none"),
        .init(output: "WRB outcome \(said)\n", status: 1),
      ])
      do {
        _ = try await ensure(empty)
        XCTFail("\(said) on a host with nothing running counted as connected")
      } catch DaemonBootstrap.Error.installFailed(let detail) {
        XCTAssertEqual(detail, why)
      }
    }
  }

  /// `connect` is the bootstrap, then the stream: a host the bootstrap refuses is never opened,
  /// and one it accepts is (the stub's `openStream` throws, which is how that shows).
  func testConnectBootstrapsBeforeItOpensTheStream() async throws {
    let mac = StubDriver([.init(output: "WRB host Darwin arm64\nWRB installed none\n")])
    do {
      _ = try await DaemonBootstrap.connect(
        host: host, driver: mac, socket: socket, daemon: bundled(_:), handOff: true,
        resources: nil, scripts: Self.scripts)
      XCTFail("connected to a Mac")
    } catch DaemonBootstrap.Error.unsupportedHost {}
    XCTAssertEqual(mac.commands.count, 1)
    let current = StubDriver([probe(installed: digest, handOff: "0 current")])
    do {
      _ = try await DaemonBootstrap.connect(
        host: host, driver: current, socket: socket, daemon: bundled(_:), handOff: true,
        resources: nil, scripts: Self.scripts)
      XCTFail("the stub's openStream answered")
    } catch HostDriverError.notImplemented(let what) {
      XCTAssertEqual(what, "openStream")
    }
  }

  /// The Ghostty resource set (#239) is keyed by the hash of its `CHECKSUMS`: a host the probe
  /// finds holding it is pushed nothing, one without it gets every file the manifest lists and the
  /// manifest itself, and a push that fails is reported without failing the connect.
  func testTheResourceSetIsPushedOnlyToAHostWithoutIt() async throws {
    // A set of two small files: the stub only answers, and the bundle's own 70 KB go through the
    // real scripts below and on the fixture.
    let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(
      "wr-set-\(UUID().uuidString.prefix(8))")
    addTeardownBlock { try? FileManager.default.removeItem(at: bundle) }
    var manifest = ""
    for (path, content) in [
      ("terminfo/78/xterm-ghostty", "entry"), ("shell-integration/zsh/.zshenv", "zsh"),
    ] {
      let file = bundle.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(content.utf8).write(to: file)
      manifest += "\(try DaemonBootstrap.digest(of: file))  \(path)\n"
    }
    try Data(manifest.utf8).write(to: bundle.appendingPathComponent("CHECKSUMS"))
    let set = try DaemonBootstrap.digest(of: bundle.appendingPathComponent("CHECKSUMS"))
    let resources = "WRB resources \(set)\n"
    let current = StubDriver([
      .init(output: probe(installed: digest, handOff: "0 current").output + resources)
    ])
    let kept = try await ensure(current, resources: bundle)
    XCTAssertEqual(kept.resources, .current)
    XCTAssertEqual(current.commands.count, 1)
    XCTAssertTrue(
      current.commands[0].hasSuffix(" '-' '/run/workroom/ghostty'"),
      current.commands[0])

    let empty = StubDriver([
      probe(installed: digest, handOff: "0 current"),
      .init(output: "WRB received\nWRB outcome installed\n"),
    ])
    let pushed = try await ensure(empty, resources: bundle)
    XCTAssertEqual(pushed.resources, .pushed)
    XCTAssertEqual(pushed.daemon, .current)
    let command = empty.commands[1]
    XCTAssertTrue(command.contains("'resources' '/run/workroom/ghostty' "), command)
    XCTAssertTrue(command.contains(" 'terminfo/78/xterm-ghostty' "), command)
    XCTAssertTrue(command.contains(" 'shell-integration/zsh/.zshenv' "), command)
    XCTAssertTrue(command.hasSuffix(" 'CHECKSUMS'"), command)

    let failing = StubDriver([
      probe(installed: digest, handOff: "0 current"),
      .init(output: "WRB received\nWRB outcome corrupt\n", status: 1),
    ])
    let failed = try await ensure(failing, resources: bundle)
    XCTAssertEqual(failed.resources, .notPushed("corrupt"))
    XCTAssertEqual(failed.daemon, .current)
  }

  /// A far side that closes its output but never exits (a child of its own holding on, say) is
  /// waited for a bounded time, then ended, and the exchange throws.
  // Value: protects=a carrier that closes its output and ignores SIGTERM, with no silence or
  // cancel, does not outlive the failed exchange; fails_when=that path stops escalating to SIGKILL
  // after its grace (#316); why_new=a plain `sleep` dies on the first SIGTERM, and the other
  // carrier tests were already sent SIGTERM by the watchdog or a cancel; seam=none
  func testACarrierThatClosesItsOutputAndIgnoresSIGTERMIsKilled() async throws {
    let stream = try HostStream.spawn(
      URL(fileURLWithPath: "/bin/sh"), ["-c", "trap '' TERM; exec 0<&- 1>&-; exec sleep 30"],
      environment: [:], handshakeTimeout: 5, purpose: .exchange)
    defer { stopIfStillRunning(stream) }
    let started = ContinuousClock.now
    do {
      _ = try await stream.communicate(nil, timeout: 20)
      XCTFail("a command that never exited returned")
    } catch HostConnectionError.serviceUnavailable(let detail) {
      XCTAssertTrue(detail.contains("did not exit"), detail)
    }
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(15))
    assertGone(stream)
  }

  /// A shell startup file on the host printing ahead of the script, or ssh's own stderr after
  /// it, is not the report.
  func testOnlyPrefixedLinesAreTheReport() throws {
    let report = try DaemonBootstrap.parseProbe(
      "Welcome to the box\nWRB host Linux x86_64\nWRB installed none\nWRB hand-off none\n"
        + "Warning: Permanently added\n")
    XCTAssertEqual(
      report, .init(system: "Linux", architecture: "x86_64", installed: nil, handOff: .notAsked))
    XCTAssertThrowsError(try DaemonBootstrap.parseProbe("Host key verification failed.\n")) {
      guard case DaemonBootstrap.Error.transportFailed(let detail) = $0 else {
        return XCTFail("\($0)")
      }
      XCTAssertTrue(detail.contains("Host key verification failed"), detail)
    }
  }

  /// A far side that hangs is ended, and the exchange throws rather than hanging the connect.
  func testAnExchangeThatHangsIsEnded() async throws {
    let stream = try HostStream.spawn(
      // `exec`, so the process ended is the one holding the stream's far end.
      URL(fileURLWithPath: "/bin/sh"), ["-c", "cat > /dev/null; exec sleep 30"],
      environment: [:], handshakeTimeout: 5, purpose: .exchange)
    let started = ContinuousClock.now
    do {
      _ = try await stream.communicate(Data("x".utf8), timeout: 0.5)
      XCTFail("a hung exchange returned")
    } catch HostConnectionError.serviceUnavailable(let detail) {
      XCTAssertTrue(detail.contains("moved nothing"), detail)
    }
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
  }

  /// A carrier that reads nothing and ignores SIGTERM (ignored dispositions survive the `exec`),
  /// so only the sockets' own shutdown can wake an exchange blocked sending to it.
  private func carrierThatNeitherReadsNorYieldsToSIGTERM() throws -> HostStream {
    try HostStream.spawn(
      URL(fileURLWithPath: "/bin/sh"), ["-c", "trap '' TERM; exec sleep 30"],
      environment: [:], handshakeTimeout: 5, purpose: .exchange)
  }

  /// The carrier has exited and been reaped. Not `kill(pid, 0)`, which a reused pid would pass
  /// (see `DaemonHarness.waitForExit`): an unexited child of ours reads 0 here.
  /// Failure-path cleanup for a carrier that ignores SIGTERM: a SIGKILL only while it is still an
  /// unexited child of ours, whose pid cannot have been reused. A passing test has seen it reaped.
  private func stopIfStillRunning(_ stream: HostStream) {
    if waitpid(stream.processIdentifier, nil, WNOHANG) == 0 {
      kill(stream.processIdentifier, SIGKILL)
    }
  }

  private func assertGone(_ stream: HostStream, line: UInt = #line) {
    XCTAssertNotEqual(
      waitpid(stream.processIdentifier, nil, WNOHANG), 0, "the carrier is still running", line: line
    )
  }

  // Value: protects=a push blocked on a far side that never reads is ended when the link goes
  // silent, reported as silence, and the carrier does not outlive it; fails_when=the watchdog
  // stops shutting down the carrier's input socket (#305), the exit check runs before the
  // watchdog's, or the exchange stops escalating to SIGKILL (#316); why_new=
  // testAnExchangeThatHangsIsEnded sends 1 byte, which never blocks; seam=none
  func testASilentFarSideThatNeverReadsDoesNotHoldABlockedPushOpen() async throws {
    let stream = try carrierThatNeitherReadsNorYieldsToSIGTERM()
    defer { stopIfStillRunning(stream) }
    let started = ContinuousClock.now
    do {
      _ = try await stream.communicate(Data(repeating: 0, count: 8_000_000), timeout: 0.5)
      XCTFail("a push nobody read returned")
    } catch HostConnectionError.serviceUnavailable(let detail) {
      XCTAssertTrue(detail.contains("moved nothing"), detail)
    }
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(15))
    assertGone(stream)
  }

  // Value: protects=a child of the carrier's own that holds the socket and ignores SIGTERM does not
  // outlive the exchange; fails_when=the escalation SIGKILLs only the carrier, not its tree (#316);
  // why_new=every other carrier test is a single process; seam=none
  func testASilentCarriersOwnChildIsKilledWithIt() async throws {
    let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      "carrier-child-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: pidFile) }
    let stream = try HostStream.spawn(
      URL(fileURLWithPath: "/bin/sh"),
      ["-c", "trap '' TERM; sleep 30 & echo $! > '\(pidFile.path)'; wait"],
      environment: [:], handshakeTimeout: 5, purpose: .exchange)
    defer { stopIfStillRunning(stream) }
    do {
      // Long enough for the shell to set its trap and write the pid before the silence ends it.
      _ = try await stream.communicate(nil, timeout: 2)
      XCTFail("a silent carrier returned")
    } catch HostConnectionError.serviceUnavailable(let detail) {
      XCTAssertTrue(detail.contains("moved nothing"), detail)
    }
    assertGone(stream)
    let child = try XCTUnwrap(
      pid_t(
        String(decoding: try Data(contentsOf: pidFile), as: UTF8.self).trimmingCharacters(
          in: .whitespacesAndNewlines)))
    // Not our child, so no `waitpid`: launchd reaps it once its parent is gone. A second is far
    // too short for its pid to come round again.
    for _ in 0..<50 where kill(child, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    let alive = kill(child, 0) == 0
    if alive { kill(child, SIGKILL) }
    XCTAssertFalse(alive, "the carrier's own child is still running")
  }

  // Value: protects=cancelling an exchange blocked sending ends it at once, and the carrier does
  // not outlive it; fails_when=cancel stops shutting down the carrier's input socket (#305), or
  // the exchange stops escalating to SIGKILL (#316); why_new=no test cancels an exchange at all;
  // seam=none
  func testCancellingAPushBlockedOnAFarSideThatNeverReadsEndsIt() async throws {
    let stream = try carrierThatNeitherReadsNorYieldsToSIGTERM()
    defer { stopIfStillRunning(stream) }
    let started = ContinuousClock.now
    let exchange = Task {
      try await stream.communicate(Data(repeating: 0, count: 8_000_000), timeout: 60)
    }
    try await Task.sleep(for: .milliseconds(300))
    exchange.cancel()
    do {
      _ = try await exchange.value
      XCTFail("a cancelled exchange returned")
    } catch is CancellationError {
    }
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(15))
    assertGone(stream)
  }

  /// The bound is on silence, not the exchange: a slow but steady far side that takes longer than
  /// the timeout is not ended (the `WRITE_TIMEOUT` lesson).
  func testASlowButSteadyExchangeIsNotEnded() async throws {
    let stream = try HostStream.spawn(
      URL(fileURLWithPath: "/bin/sh"),
      ["-c", "for i in 1 2 3 4 5 6 7 8 9 10; do echo x; sleep 0.2; done"],
      environment: [:], handshakeTimeout: 5, purpose: .exchange)
    let (status, output) = try await stream.communicate(nil, timeout: 1)
    XCTAssertEqual(status, 0)
    XCTAssertEqual(output, String(repeating: "x\n", count: 10))
  }

  /// The same on the send side, which is the 11 MB push: a far side that reads slowly, taking
  /// longer than the bound in all, is not ended, because every piece sent resets it. One `send`
  /// of the whole input, or a bound not reset by sending, ends this one.
  ///
  /// Not a race with the clock (#600). The push starts only once the far side says it is reading,
  /// so its startup is never silence. Its pace (32 KiB, then 0.1 s) puts each gap well inside the
  /// 2 s bound even on a loaded runner, and 31 such gaps take at least 3.1 s, longer than the
  /// bound, which the elapsed-time check pins.
  func testASlowReaderIsNotEnded() async throws {
    let ready = FileManager.default.temporaryDirectory
      .appendingPathComponent("slow-reader-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: ready) }
    let stream = try HostStream.spawn(
      URL(fileURLWithPath: "/bin/sh"),
      [
        "-c",
        ": > \"$0\"; while [ $(( $(head -c 32768 | wc -c) )) -gt 0 ]; do sleep 0.1; done;"
          + " echo drained",
        ready.path,
      ], environment: [:], handshakeTimeout: 5, purpose: .exchange)
    defer { stopIfStillRunning(stream) }
    let deadline = ContinuousClock.now + .seconds(30)
    while !FileManager.default.fileExists(atPath: ready.path) {
      guard ContinuousClock.now < deadline else { return XCTFail("the far side never started") }
      try await Task.sleep(for: .milliseconds(10))
    }
    let bound: TimeInterval = 2
    let started = ContinuousClock.now
    let (status, output) = try await stream.communicate(
      Data(repeating: 0, count: 1_000_000), timeout: bound)
    XCTAssertEqual(status, 0)
    XCTAssertEqual(output, "drained\n")
    XCTAssertGreaterThan(
      ContinuousClock.now - started, .seconds(bound),
      "the exchange must outlast the bound, or this does not show the bound is on silence")
  }

  /// A far side that stops reading mid-push still gets to answer: what it printed before it
  /// closed its stdin comes back, with its status, rather than the send's `EPIPE` as an error.
  func testAFarSideThatStopsReadingStillAnswers() async throws {
    let stream = try HostStream.spawn(
      URL(fileURLWithPath: "/bin/sh"), ["-c", "echo said; exec 0<&-; exit 4"],
      environment: [:], handshakeTimeout: 5, purpose: .exchange)
    let (status, output) = try await stream.communicate(
      Data(repeating: 0, count: 1_000_000), timeout: 5)
    XCTAssertEqual(status, 4)
    XCTAssertEqual(output, "said\n")
  }

  /// What the command printed comes back whole, with its stderr after, and its status.
  ///
  /// Many times over: the end of the input once failed to wake a `wc` blocked in `read`, in about
  /// one exchange in twenty here (#305), which one exchange would catch only now and then.
  func testAnExchangeReturnsWhatTheCommandSaidAndItsStatus() async throws {
    for attempt in 1...40 {
      let stream = try HostStream.spawn(
        URL(fileURLWithPath: "/bin/sh"),
        ["-c", "n=$(wc -c | tr -d ' '); echo \"got $n\"; echo oops >&2; exit 3"],
        environment: [:], handshakeTimeout: 5, purpose: .exchange)
      let (status, output) = try await stream.communicate(
        Data(repeating: 0, count: 100_000), timeout: 5)
      XCTAssertEqual(status, 3, "attempt \(attempt)")
      XCTAssertEqual(output, "got 100000\noops\n", "attempt \(attempt)")
    }
  }

  /// A host's shell startup can print anything ahead of the script; only the last 1 MiB is kept,
  /// and the report, which comes after all of it, is in that.
  func testAChattyStartupDoesNotDropTheReport() async throws {
    let stream = try HostStream.spawn(
      URL(fileURLWithPath: "/bin/sh"),
      ["-c", "head -c 3000000 /dev/zero | tr '\\0' x; echo; echo 'WRB host Linux aarch64'"],
      environment: [:], handshakeTimeout: 5, purpose: .exchange)
    let (status, output) = try await stream.communicate(nil, timeout: 5)
    XCTAssertEqual(status, 0)
    XCTAssertLessThanOrEqual(output.utf8.count, 1024 * 1024)
    XCTAssertTrue(output.hasSuffix("WRB host Linux aarch64\n"), String(output.suffix(40)))
  }

}
