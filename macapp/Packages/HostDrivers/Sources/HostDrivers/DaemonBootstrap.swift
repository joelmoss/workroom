import CryptoKit
import DaemonConnection
import Foundation
import WorkroomDomain
import WorkroomSystem
import os

/// Puts the Linux daemon this app bundles on a remote host, and replaces the one running there
/// with it, before any service connects (#231; design doc, "Daemon bootstrap over the transport").
/// Workroom.app is the one source of the daemon: no provider image carries it, so a host with none
/// gets it on first connect, and a host running an older one is handed off to this one (#230),
/// keeping every shell. `connect` is the way to a remote host's services; nothing else should
/// open a service stream to one.
///
/// The far side of this is two shell scripts (`Resources/daemon-bootstrap`, run through
/// `HostDriver.exec`), which also say where the binary goes: **beside the socket**
/// (`DaemonInstall.binary(besideSocket:)`), in the socket's 0700 directory, which is the trust boundary already
/// (a client of the socket can type into every session). The supervisor starts the daemon from
/// there, and the relay and the attach run it from there. The scripts stage a pushed binary, run it
/// once (`protocol`), offer it to the running daemon (`hand-off`, which checks that the new program
/// can restore every session), and rename it into place only when nothing refused it: relay,
/// attach and the supervisor execute the on-disk file, so an unchecked one there would break them
/// even while the old daemon lives. A refusal leaves the old daemon running, and the app connects to
/// it over the versioned envelope.
///
/// A container the app made is the exception (#308, `DaemonPlacingDriver`): its daemon is its
/// entrypoint, in a root-owned folder outside the socket's, which the remote user can't write. So
/// its runtime puts the binary there (Docker copies it in beside the running one, Apple's mounts it
/// from this Mac), and a third script (`placed.sh`) does the install's checks on it in place. The
/// probe is the same, pointed at the entrypoint.
/// An SSH host has no supervisor: its driver opts into `startsDaemon`, and connect runs start.sh
/// when nothing listens, including a stale socket after a kill or reboot. The daemon stays running.
///
/// Two hashes answer two questions. The app hashes its bundled binary (SHA-256) and the probe
/// hashes the installed one, which decides whether to push at all: the same build pushes nothing.
/// The daemon hashes its own program at startup (`handoff.rs`, a process-local hash) and answers
/// `current` when the file it is offered is that program, which decides whether to hand off. The
/// probe asks for a hand-off only when the installed file IS the bundled one, so the app never
/// hands off to a binary it does not recognise: a different one is replaced by the install first,
/// which does its own hand-off.
///
/// What the app bundles is the app's to find, and each entry point takes it: `daemon` (the Linux
/// daemon for an architecture), `resources` (the Ghostty set) and `scripts` (a far-side script by
/// name). The app's own entry points pass its bundle (`DaemonBootstrap+Bundle.swift`).
public enum DaemonBootstrap {
  /// Where a daemon this bootstrap starts keeps its screens: beside its socket. It keeps its pane
  /// layouts beside those (`<socket's folder>/layouts`). A host setup that clears a copied disk's
  /// screens (railway.sh) derives the same paths from the socket, and removes them, so a relative
  /// socket, which would resolve against wherever a login lands, is refused.
  public static func screens(besideSocket socket: String) throws -> String {
    guard socket.hasPrefix("/") else {
      throw HostDriverError.invalidConfiguration(
        "the daemon's socket must be an absolute path, not \(socket)")
    }
    return (socket as NSString).deletingLastPathComponent + "/screens"
  }

  public struct Outcome: Equatable, Sendable {
    public enum Daemon: Equatable, Sendable {
      /// The daemon runs this app's binary.
      case current
      /// Nothing was running, and this app's binary is installed. The supervisor starts it on a
      /// provider host; this connect starts it on an SSH host, including after a kill or reboot.
      case installed
      /// The running daemon replaced its program with this app's, keeping every session.
      case handedOff
      /// What is there was left as it is, with why: the daemon predates hand-off, or refused
      /// (busy, or this binary cannot restore its sessions), or hand-off is off, or this build
      /// has no daemon for the host, or the host cannot hash, or the install did not go through.
      /// The app connects to whatever runs, over the versioned envelope.
      case keptOlder(String)
      /// The host runs a daemon built after this app's, which is never replaced with an older one
      /// (#255, D13): two Macs on different builds would otherwise swap the host's daemon on every
      /// connect. The app connects to it over the versioned envelope.
      case keptNewer(String)
    }
    /// Ghostty's terminfo and shell integration beside the daemon (#239), for the host's panes.
    public enum Resources: Equatable, Sendable {
      /// The host holds this build's set; nothing crossed.
      case current
      case pushed
      /// The host has no set from this build, with why. Its panes run as `xterm-256color`, without
      /// the integration: the remote attach checks for the set when it starts.
      case notPushed(String)
    }
    public let architecture: String
    /// Whether the binary crossed the transport. False for a host already holding this build.
    public let pushed: Bool
    public let daemon: Daemon
    /// Nil when this build had no set to push (a test's).
    public var resources: Resources? = nil
    /// A daemon this connect started on an unsupervised host, recorded in the bootstrap log.
    public var startedPID: Int32? = nil
    /// The Workroom skill for the host's coding agents (#697), when `ensure` installed or removed
    /// it; nil when it left the host alone. Never fails the connect.
    public var workroomSkill: WorkroomSkill? = nil
    /// The probe found Workroom's record of a skill it installed on the host, so a removal has
    /// something to look at (`WRB skill`).
    public var skillFound = false

    public enum WorkroomSkill: Equatable, Sendable {
      /// What `workroom skill` said of each skill folder.
      case done([Entry])
      /// It didn't run, or failed: a host daemon from before `workroom skill`, say, with why.
      case failed(String)

      /// One skill folder's state, as `workroom skill --json` says it: `installed`, `updated`,
      /// `current`, `removed`, `absent`, `no-agent`, `not-ours`, `edited` or `failed`.
      public struct Entry: Equatable, Sendable, Decodable {
        public let agent: String
        public let path: String
        public let state: String
        public let message: String?
        /// A removal kept this profile (its program not found while its folder is there, say), so
        /// it may still have the hooks. The CLI writes `kept` only when true.
        public let kept: Bool

        public init(
          agent: String, path: String, state: String, message: String? = nil, kept: Bool = false
        ) {
          self.agent = agent
          self.path = path
          self.state = state
          self.message = message
          self.kept = kept
        }

        private enum CodingKeys: String, CodingKey { case agent, path, state, message, kept }

        public init(from decoder: any Decoder) throws {
          let container = try decoder.container(keyedBy: CodingKeys.self)
          agent = try container.decode(String.self, forKey: .agent)
          path = try container.decode(String.self, forKey: .path)
          state = try container.decode(String.self, forKey: .state)
          message = try container.decodeIfPresent(String.self, forKey: .message)
          kept = try container.decodeIfPresent(Bool.self, forKey: .kept) ?? false
        }
      }

      /// For the log, and tests: `claude installed, codex no-agent`, or the failure.
      public var summary: String {
        switch self {
        case .done(let entries) where entries.isEmpty: "nothing to do"
        case .done(let entries): entries.map { "\($0.agent) \($0.state)" }.joined(separator: ", ")
        case .failed(let why): why
        }
      }
    }

    public init(
      architecture: String, pushed: Bool, daemon: Daemon, resources: Resources? = nil,
      startedPID: Int32? = nil, workroomSkill: WorkroomSkill? = nil
    ) {
      self.architecture = architecture
      self.pushed = pushed
      self.daemon = daemon
      self.resources = resources
      self.startedPID = startedPID
      self.workroomSkill = workroomSkill
    }
  }

  /// What a connect does with the Workroom skill on the host (#697): Settings ▸ AI Agents' toggle
  /// on installs it; turned off, the skill Workroom installed there is removed; otherwise, as for a
  /// build that never had it on, nothing on the host is touched.
  public enum WorkroomSkillPolicy: Equatable, Sendable {
    case install
    case remove
    case leave
  }

  /// Whose want of the Agents hooks plugin a sync speaks for (#768, #769). A stable, a Nightly
  /// and a Dev app share a host's plugin, each with its own Labs setting, so the host records each
  /// app by its bundle id: an `install` adds it, and a `remove` takes away only its own want,
  /// uninstalling once no app wants it. `everyone` is the user's "remove everywhere"
  /// (`remove --all`); an `install` for it records the `cli` owner.
  public enum AgentHooksOwner: Equatable, Sendable {
    case app(String)
    case everyone

    /// This app, by its bundle id (a bundle with none never speaks for a channel's).
    public static var thisApp: AgentHooksOwner {
      .app(Bundle.main.bundleIdentifier ?? "workroom-app")
    }

    /// What `workroom agent-hooks <action>` is told of it.
    func arguments(removing: Bool) -> [String] {
      switch self {
      case .app(let id): ["--owner", id]
      case .everyone: removing ? ["--all"] : []
      }
    }
  }

  public enum Error: Swift.Error, Equatable, LocalizedError {
    /// The probe said `uname -s -m`, and it is not a Linux this app has a daemon for.
    case unsupportedHost(String)
    /// The host has no daemon, and this build bundles none for its architecture.
    case noBundledDaemon(String)
    /// An exchange with the host that did not go through: ssh refused it, the link died or went
    /// silent, or a script's report was cut short. Either script's.
    case transportFailed(String)
    /// The script itself said no (the bundled daemon does not run there, say), on a host with
    /// nothing else to connect to.
    case installFailed(String)
    /// This build is missing a script: a packaging bug, never a host's condition.
    case missingScript(String)
    /// The host was made by an older Nightly or Dev build, before the daemon was renamed (#525):
    /// its supervisor only starts `wr-agent`, which this build can't change, so the workroom has
    /// to be made again (eng review D3).
    case olderLayout

    public var errorDescription: String? {
      switch self {
      case .unsupportedHost(let host): return "No daemon for this host: \(host)."
      case .noBundledDaemon(let arch):
        return "The host has no daemon, and this build bundles none for \(arch)."
      case .transportFailed(let detail): return "Could not reach the host's daemon: \(detail)"
      case .installFailed(let detail): return "Could not install the daemon: \(detail)"
      case .missingScript(let name): return "This build has no daemon-bootstrap/\(name).sh."
      case .olderLayout: return DaemonInstall.formerLayoutMessage
      }
    }
  }

  /// How long an exchange may go with nothing sent or received before it is given up on: a bound
  /// on silence, never on the whole transfer, which would make it a throughput floor for the 11 MB
  /// push (the `WRITE_TIMEOUT` lesson in macapp/AGENTS.md). The longest silence is the hand-off
  /// CLI's own waits: ssh connecting (10 s), the daemon's bounds (5.7 s), its read of the answer
  /// (30 s) and its greeting from the new program (10 s).
  static let timeout: TimeInterval = 60
  static let architectures = ["aarch64", "x86_64"]

  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "PersistentSession")

  /// What a connect made of the Workroom skill on a host: the policy it was given, and what came
  /// of it (nil when nothing ran).
  public typealias WorkroomSkillCallback =
    @Sendable (WorkroomSkillPolicy, Outcome.WorkroomSkill?) -> Void

  /// The bootstrap, then the connection: the one way to a remote host's services.
  ///
  /// The Workroom skill (`workroomSkill`) is synced once the connection is up, in a task of its
  /// own and bounded (`syncWorkroomSkill`), so it never holds a connect up; `onWorkroomSkill`
  /// hears how it went.
  ///
  /// Claude Code's resume hook (`resumeHook`, #828) is synced the same way, after the skill:
  /// `onResumeHook` hears how it went.
  ///
  /// The Agents hooks plugin for Claude Code and Codex (`agentHooks`, #768, #769) is synced the
  /// same way, last, for `agentHooksOwner` (this app, unless told otherwise): `onAgentHooks`
  /// hears how it went.
  public static func connect(
    host: HostID, driver: any HostDriver, socket: String, daemon: (String) -> URL?,
    handOff: Bool = true, resources: URL?, scripts: ScriptLocator,
    workroomSkill: WorkroomSkillPolicy = .leave, onWorkroomSkill: WorkroomSkillCallback? = nil,
    resumeHook: WorkroomSkillPolicy = .leave, onResumeHook: WorkroomSkillCallback? = nil,
    agentHooks: WorkroomSkillPolicy = .leave, agentHooksOwner: AgentHooksOwner = .thisApp,
    onAgentHooks: WorkroomSkillCallback? = nil
  ) async throws -> DaemonClient {
    let outcome = try await ensure(
      host: host, driver: driver, socket: socket, daemon: daemon, handOff: handOff,
      resources: resources, scripts: scripts)
    logger.notice("daemon bootstrap: \(String(describing: outcome), privacy: .public)")
    let client = try await DaemonClient.connect(
      host: host, stream: try await driver.openStream(to: host))
    if workroomSkill != .leave || resumeHook != .leave || agentHooks != .leave {
      let found = outcome.skillFound
      Task.detached {
        if workroomSkill != .leave {
          let result = await syncWorkroomSkill(
            workroomSkill, found: found, host: host, driver: driver, socket: socket)
          logger.notice(
            "workroom skill: \(result?.summary ?? "nothing to do", privacy: .public)")
          onWorkroomSkill?(workroomSkill, result)
        }
        if resumeHook != .leave {
          let result = await syncResumeHook(
            resumeHook, host: host, driver: driver, socket: socket)
          logger.notice(
            "claude resume hook: \(result?.summary ?? "nothing to do", privacy: .public)")
          onResumeHook?(resumeHook, result)
        }
        if agentHooks != .leave {
          let result = await syncAgentHooks(
            agentHooks, owner: agentHooksOwner, host: host, driver: driver, socket: socket)
          logger.notice(
            "agent hooks: \(result?.summary ?? "nothing to do", privacy: .public)")
          onAgentHooks?(agentHooks, result)
        }
      }
    }
    return client
  }

  /// Makes sure the host runs this app's daemon, as far as the policy above allows, and says what
  /// it found. Safe to run on every connect: a host already holding this build costs one probe.
  ///
  /// `daemon` finds the bundled binary for an architecture (the bundle's, or a test's), and
  /// `resources` is the bundled Ghostty tree whose terminfo and shell integration go beside it.
  /// `scripts` finds a far-side script by name (`script(named:in:)`).
  /// `handOff` is on in every build, as the local hand-off (`DaemonHandOff`) is: off, a
  /// remote host keeps its first daemon until the box restarts, since its supervisor never lets it
  /// idle out, and so never gets a newer build's services.
  /// `workroomSkill` says what to do with the Workroom skill for the host's coding agents, once the
  /// daemon is in place (`syncWorkroomSkill`), awaited here; `connect` syncs it after the
  /// connection instead.
  public static func ensure(
    host: HostID, driver: any HostDriver, socket: String, daemon: (String) -> URL?,
    handOff: Bool = true, resources: URL?, scripts: ScriptLocator,
    workroomSkill: WorkroomSkillPolicy = .leave
  ) async throws -> Outcome {
    var skillFound = false
    var outcome = try await prepare(
      host: host, driver: driver, socket: socket, daemon: daemon, handOff: handOff,
      resources: resources, scripts: scripts, skillFound: &skillFound)
    if driver.startsDaemon {
      switch outcome.daemon {
      case .current, .handedOff: break
      case .installed, .keptOlder, .keptNewer:
        // A retained newer build must be started too: an older Mac can be the first to reconnect
        // after the server reboots. start.sh first checks for a listener, so a live daemon is kept.
        outcome.startedPID = try await start(
          host: host, driver: driver, socket: socket, scripts: scripts)
      }
    }
    outcome.skillFound = skillFound
    outcome.workroomSkill = await syncWorkroomSkill(
      workroomSkill, found: skillFound, host: host, driver: driver, socket: socket)
    return outcome
  }

  /// How long a skill sync may go silent: the host's login-shell read takes up to 10 s, and the
  /// rest is a few files.
  static let skillTimeout: TimeInterval = 30

  /// Installs or removes the Workroom skill on the host with the host's own binary, which alone
  /// decides what there is Workroom's (`workroom skill`, #697), with `CLAUDE_CONFIG_DIR` and
  /// `CODEX_HOME` from the host user's login environment: installed on every connect while the
  /// setting is on, so the skill's text keeps up with the host's binary; removed when the setting
  /// was turned off and the probe found Workroom's record of a skill there, so a removal that
  /// finds nothing costs no exec. A failure, such as a kept daemon from before `skill` was, is
  /// reported and never fails the connect.
  public static func syncWorkroomSkill(
    _ policy: WorkroomSkillPolicy, found: Bool, host: HostID, driver: any HostDriver, socket: String
  ) async -> Outcome.WorkroomSkill? {
    let action: String
    switch policy {
    case .leave: return nil
    case .remove where !found: return nil
    case .remove: action = "remove"
    case .install: action = "install"
    }
    let binary =
      (driver as? any DaemonPlacingDriver)?.daemonPath(on: host)
      ?? DaemonInstall.binary(besideSocket: socket)
    do {
      let stream = try await driver.exec(
        [binary, "skill", action, "--login-environment", "--json"].map(PosixShell.quoted)
          .joined(separator: " "),
        on: host)
      let answer = try await stream.communicate(nil, timeout: skillTimeout)
      return workroomSkillOutcome(status: answer.status, output: answer.output)
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  /// What `workroom skill --json` answered: each coding agent's state, or why it didn't run. Anything a
  /// login's startup printed ahead of the envelope is skipped.
  static func workroomSkillOutcome(status: Int32, output: String) -> Outcome.WorkroomSkill {
    struct Envelope: Decodable {
      let ok: Bool
      let skills: [Outcome.WorkroomSkill.Entry]?
    }
    let envelope = output.split(whereSeparator: \.isNewline).reversed().lazy
      .compactMap { try? JSONDecoder().decode(Envelope.self, from: Data($0.utf8)) }.first
    guard status == 0, let envelope, envelope.ok, let skills = envelope.skills else {
      let said = output.trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed(said.isEmpty ? "skill exited \(status)" : said)
    }
    return .done(skills)
  }

  /// Installs or removes Claude Code's resume hook (#828) in each Claude profile on the host with
  /// the host's own binary (`workroom resume-hook`), which alone decides what in a
  /// `settings.json` is Workroom's, with `CLAUDE_CONFIG_DIR` from the host user's login
  /// environment: installed on every connect while Settings ▸ Terminal's "Resume programs after a
  /// restart" is on, removed on each connect after it was turned off until that goes through. A
  /// failure, such as a kept daemon from before `resume-hook` was, is reported and never fails the
  /// connect. The entries are `workroom skill`'s shape, one per profile's `settings.json`.
  public static func syncResumeHook(
    _ policy: WorkroomSkillPolicy, host: HostID, driver: any HostDriver, socket: String
  ) async -> Outcome.WorkroomSkill? {
    let action: String
    switch policy {
    case .leave: return nil
    case .remove: action = "remove"
    case .install: action = "install"
    }
    let binary =
      (driver as? any DaemonPlacingDriver)?.daemonPath(on: host)
      ?? DaemonInstall.binary(besideSocket: socket)
    do {
      let stream = try await driver.exec(
        [binary, "resume-hook", action, "--login-environment", "--json"].map(PosixShell.quoted)
          .joined(separator: " "),
        on: host)
      let answer = try await stream.communicate(nil, timeout: skillTimeout)
      return resumeHookOutcome(status: answer.status, output: answer.output)
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  /// What `workroom resume-hook --json` answered: each profile's state, or why it didn't run.
  /// Anything a login's startup printed ahead of the envelope is skipped.
  static func resumeHookOutcome(status: Int32, output: String) -> Outcome.WorkroomSkill {
    struct Envelope: Decodable {
      let ok: Bool
      let profiles: [Outcome.WorkroomSkill.Entry]?
    }
    let envelope = output.split(whereSeparator: \.isNewline).reversed().lazy
      .compactMap { try? JSONDecoder().decode(Envelope.self, from: Data($0.utf8)) }.first
    guard status == 0, let envelope, envelope.ok, let profiles = envelope.profiles else {
      let said = output.trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed(said.isEmpty ? "resume-hook exited \(status)" : said)
    }
    return .done(profiles)
  }

  /// How long an Agents hooks sync may go silent. `workroom agent-hooks` prints only once it is
  /// done, and bounds its own whole run at 240 s (`OVERALL_TIMEOUT` in `agent_hooks.rs`: the
  /// login-shell read, the wait for another app's run to finish, and each `claude plugin` and
  /// `codex plugin` command, each bounded at 60 s), so this waits 300 s: the CLI's worst case and
  /// the link's own time to spare. Change the two together. Typically a few seconds; it runs after
  /// the connect, so it never holds one up.
  static let agentHooksTimeout: TimeInterval = 300

  /// Installs or removes the Agents hooks plugin for Claude Code and Codex (#768, #769) on the
  /// host with the host's own binary (`workroom agent-hooks`), which writes the plugin folder and
  /// runs each program's own plugin commands, with `PATH`, `CLAUDE_CONFIG_DIR` and `CODEX_HOME`
  /// from the host user's login environment. The app asks for `install` on every connect while
  /// Settings ▸ Labs ▸ Agents has the hooks installed, and `remove` while it doesn't, until that
  /// goes through; `leave` (the default) runs nothing. Both are for `owner` (`AgentHooksOwner`): a
  /// `remove` for this app keeps the plugin while another app on the host still wants it, and one
  /// on a host that never had it runs nothing there and answers no entries. A failure, such as a
  /// kept daemon from before `agent-hooks` was, is reported and never fails the connect. The
  /// entries are `workroom skill`'s shape, one per Claude profile and Codex home, each state
  /// `installed`, `not-installed`, `program-missing` or `failed`.
  public static func syncAgentHooks(
    _ policy: WorkroomSkillPolicy, owner: AgentHooksOwner = .thisApp, host: HostID,
    driver: any HostDriver, socket: String
  ) async -> Outcome.WorkroomSkill? {
    let action: String
    switch policy {
    case .leave: return nil
    case .remove: action = "remove"
    case .install: action = "install"
    }
    let binary =
      (driver as? any DaemonPlacingDriver)?.daemonPath(on: host)
      ?? DaemonInstall.binary(besideSocket: socket)
    let arguments =
      [binary, "agent-hooks", action] + owner.arguments(removing: policy == .remove)
      + ["--login-environment", "--json"]
    do {
      let stream = try await driver.exec(
        arguments.map(PosixShell.quoted).joined(separator: " "), on: host)
      let answer = try await stream.communicate(nil, timeout: agentHooksTimeout)
      return agentHooksOutcome(status: answer.status, output: answer.output)
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  /// What `workroom agent-hooks --json` answered: each profile's state, or why it didn't run.
  /// Anything a login's startup printed ahead of the envelope is skipped.
  static func agentHooksOutcome(status: Int32, output: String) -> Outcome.WorkroomSkill {
    struct Envelope: Decodable {
      let ok: Bool
      let profiles: [Outcome.WorkroomSkill.Entry]?
    }
    let envelope = output.split(whereSeparator: \.isNewline).reversed().lazy
      .compactMap { try? JSONDecoder().decode(Envelope.self, from: Data($0.utf8)) }.first
    guard status == 0, let envelope, envelope.ok, let profiles = envelope.profiles else {
      let said = output.trimmingCharacters(in: .whitespacesAndNewlines)
      return .failed(said.isEmpty ? "agent-hooks exited \(status)" : said)
    }
    return .done(profiles)
  }

  private static func prepare(
    host: HostID, driver: any HostDriver, socket: String, daemon: (String) -> URL?,
    handOff: Bool, resources: URL?, scripts: ScriptLocator, skillFound: inout Bool
  ) async throws -> Outcome {
    // A container's driver places its daemon itself (#308), outside the socket's folder.
    let placing = driver as? any DaemonPlacingDriver
    let placed = placing?.daemonPath(on: host)
    let binary = placed ?? DaemonInstall.binary(besideSocket: socket)
    let urls = architectures.compactMap { architecture in
      daemon(architecture).map { (architecture, $0) }
    }
    // Reading and hashing two 11 MB files is blocking work, off the cooperative pool.
    let bundled: [String: (url: URL, digest: String, build: UInt64, daemonBuild: String?)] =
      try await runBlocking {
        try Dictionary(
          uniqueKeysWithValues: urls.map { architecture, url in
            let data = try Data(contentsOf: url)
            return (
              architecture,
              (url, digest(of: data), buildNumber(in: data), daemonBuild(in: data))
            )
          })
      }
    let probe = try await run(
      script: "probe", in: scripts, on: host, driver: driver, input: nil,
      arguments: [binary, socket, handOff ? "1" : "0"]
        + architectures.map { bundled[$0]?.digest ?? "-" } + [
          DaemonInstall.resources(besideSocket: socket),
          DaemonInstall.formerBinary(besideSocket: socket),
        ] + (driver.startsDaemon ? ["1"] : []))
    let report = try parseProbe(probe.output)
    skillFound = report.workroomSkill
    if report.former { throw Error.olderLayout }
    // A probe cut off part way (its hand-off is the long step) would read as "not asked".
    guard probe.status == 0 else {
      throw Error.transportFailed("the probe did not finish (exit \(probe.status))")
    }
    guard report.system == "Linux", architectures.contains(report.architecture) else {
      throw Error.unsupportedHost("\(report.system) \(report.architecture)")
    }
    let architecture = report.architecture
    // Never an older daemon over a newer one (#255, D13), nor its terminfo and shell integration:
    // one set serves every pane on the host, and the newer daemon's clients expect their own.
    let hostIsNewer: Bool = {
      guard let theirs = report.build, let ours = bundled[architecture]?.build, ours > 0 else {
        return false
      }
      return theirs > ours
    }()
    let set =
      hostIsNewer
      ? resources.map { _ in .notPushed("the host runs a newer build") }
      : await ensureResources(
        resources, installed: report.resources,
        directory: DaemonInstall.resources(besideSocket: socket),
        on: host, driver: driver, scripts: scripts)
    guard
      let (url, digest, build) = bundled[architecture].map({ ($0.url, $0.digest, $0.build) })
    else {
      guard report.installed != nil else { throw Error.noBundledDaemon(architecture) }
      return Outcome(
        architecture: architecture, pushed: false,
        daemon: .keptOlder("this build has no daemon for \(architecture)"), resources: set)
    }
    // Nothing to compare against, and the install would refuse the push for the same reason. A
    // placed daemon needs no hash: it is placed again, and the hand-off says whether it changed.
    if report.installed == "unknown", placed == nil {
      return Outcome(
        architecture: architecture, pushed: false,
        daemon: .keptOlder("the host has no sha256sum"), resources: set)
    }
    if report.installed == digest {
      let daemon: Outcome.Daemon
      switch report.handOff {
      case .off: daemon = .keptOlder("hand-off is off")
      // The file is there and nothing listens: the supervisor's to start, as after a reboot.
      case .noSocket: daemon = .installed
      case .notAsked, .answered(0, "current"): daemon = .current
      case .answered(0, _): daemon = .handedOff
      case .answered(3, _): daemon = .keptOlder("the daemon predates hand-off")
      case .answered(92, let said):
        daemon =
          said.contains("no daemon listening") ? .installed : .keptOlder("the daemon did not greet")
      case .answered(_, let said):
        daemon = .keptOlder(said.isEmpty ? "the hand-off was refused" : said)
      }
      return Outcome(architecture: architecture, pushed: false, daemon: daemon, resources: set)
    }

    // Never an older daemon over a newer one (#255, D13). A host daemon that predates build numbers
    // reports none, and is replaced; so is everything when this build has no number (0).
    if let theirs = report.build, build > 0, theirs > build {
      return Outcome(
        architecture: architecture, pushed: false,
        daemon: .keptNewer("the host runs build \(theirs), newer than this app's \(build)"),
        resources: set)
    }
    // The same build of the same daemon, stamped for another channel or version: a Nightly and a
    // stable app of one commit, sharing the host (ADR 0036). Nothing to push, or each would push
    // over the other on every connect; only a host that is older gets this one (#681).
    if let theirs = report.build, build > 0, theirs == build,
      let ours = bundled[architecture]?.daemonBuild, report.daemonBuild == ours
    {
      return Outcome(
        architecture: architecture, pushed: false,
        daemon: report.handOff == .noSocket ? .installed : .current, resources: set)
    }

    if let placing, placed != nil {
      let daemon = try await place(
        url, on: host, driver: placing, socket: socket, handOff: handOff,
        hasDaemon: report.installed != nil, scripts: scripts)
      return Outcome(architecture: architecture, pushed: true, daemon: daemon, resources: set)
    }

    let elf = try await runBlocking { try Data(contentsOf: url) }
    let install: (status: Int32, output: String)
    do {
      install = try await run(
        script: "install", in: scripts, on: host, driver: driver, input: elf,
        arguments: [binary, socket, handOff ? "1" : "0", digest]
          + (driver.startsDaemon ? ["1"] : []))
    } catch Error.transportFailed(let detail) {
      // Refuse rather than kill, at the transport too: an install that could not be carried out
      // (a link that dropped mid-push, or went silent) leaves whatever daemon is there, and the
      // app connects to it. Only a host with nothing to connect to fails.
      guard report.installed != nil else { throw Error.transportFailed(detail) }
      return Outcome(
        architecture: architecture, pushed: true,
        daemon: .keptOlder("the install failed: \(detail)"), resources: set)
    }
    return Outcome(
      architecture: architecture, pushed: true,
      daemon: try installed(
        after: install, hasDaemon: report.installed != nil, startsDaemon: driver.startsDaemon),
      resources: set)
  }

  /// SSH hosts have no supervisor. Once the start exchange has ended, a separate exec proves the
  /// daemon survived that ssh login closing: some servers' logind policy kills its whole scope.
  private static func start(
    host: HostID, driver: any HostDriver, socket: String, scripts: ScriptLocator
  ) async throws -> Int32? {
    let binary = DaemonInstall.binary(besideSocket: socket)
    let directory = (socket as NSString).deletingLastPathComponent
    let result = try await run(
      script: "start", in: scripts, on: host, driver: driver, input: nil,
      arguments: [binary, socket, try screens(besideSocket: socket), "never"])
    guard result.status == 0, reports(in: result.output)["serving"]?.first == "yes" else {
      let reason = reports(in: result.output)["error"]?.joined(separator: " ")
      throw Error.installFailed(
        reason ?? "the daemon did not start; check \(directory)/workroomd.log on the host")
    }
    let check = try await driver.exec(
      ([binary, "list", "--socket", socket].map(PosixShell.quoted).joined(separator: " ")),
      on: host)
    let answer = try await check.communicate(nil, timeout: timeout)
    if answer.status == 255 {
      throw Error.transportFailed(answer.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    guard answer.status == 0 else {
      // With linger on, start.sh runs the daemon under the user's systemd manager, which logout
      // doesn't end (#665). It reports why when that failed and it fell back to a plain start.
      if let failure = reports(in: result.output)["systemd-run-failed"] {
        throw Error.installFailed(
          "the server ended the daemon when the app's SSH login closed, and starting it under your "
            + "systemd user manager failed: \(failure.joined(separator: " ")). Check that "
            + "systemctl --user works on the server, then connect again.")
      }
      throw Error.installFailed(
        "the server ended the daemon when the app's SSH login closed: its systemd-logind setting "
          + "KillUserProcesses=yes ends a user's processes at logout. To keep the daemon running, "
          + "run loginctl enable-linger on the server, or ask its administrator to, then connect "
          + "again.")
    }
    return reports(in: result.output)["started"]?.first.flatMap(Int32.init)
  }

  /// What became of the daemon, by the outcome install.sh or placed.sh ended on.
  private static func installed(
    after script: (status: Int32, output: String), hasDaemon: Bool, startsDaemon: Bool = false
  ) throws -> Outcome.Daemon {
    let (outcome, serving) = parseInstall(script.output)
    switch outcome.first {
    case "installed":
      // `serving` is always printed after `installed`; its absence is an install cut short.
      guard let serving else { throw Error.installFailed("the install did not finish") }
      guard serving || startsDaemon else {
        throw Error.installFailed("installed, but the supervisor did not start it within 10s")
      }
      return .installed
    case "handed-off": return .handedOff
    case "current": return .current
    case "kept-older": return .keptOlder(outcome.dropFirst().joined(separator: " "))
    case "refused": return .keptOlder("refused: " + outcome.dropFirst().joined(separator: " "))
    case .some:
      // The script said no before anything was replaced. A daemon already there is still a
      // daemon, and the app connects to it; a host with none has nothing to run.
      let why = describe(outcome)
      guard hasDaemon else { throw Error.installFailed(why) }
      return .keptOlder("the install failed: \(why)")
    case nil:
      // A report cut short (`received` but no outcome: the link went mid-check): as above.
      let said = script.output.trimmingCharacters(in: .whitespacesAndNewlines)
      let why = said.isEmpty ? "the install said nothing (exit \(script.status))" : said
      guard hasDaemon else { throw Error.installFailed(why) }
      return .keptOlder("the install did not finish: \(why)")
    }
  }

  /// Has the driver place this build's daemon (#308), then checks it runs and offers it to the
  /// running daemon (placed.sh), and has the driver move a staged one into place, or remove it when
  /// it didn't go in. As the install, a host with a daemon keeps it when this one doesn't go in,
  /// and one with none fails.
  private static func place(
    _ url: URL, on host: HostID, driver: any DaemonPlacingDriver, socket: String, handOff: Bool,
    hasDaemon: Bool, scripts: ScriptLocator
  ) async throws -> Outcome.Daemon {
    let placed: (path: String, staged: Bool)
    do {
      placed = try await driver.placeDaemon(url, on: host)
    } catch {
      guard hasDaemon else { throw Error.installFailed(error.localizedDescription) }
      return .keptOlder("the daemon could not be placed: \(error.localizedDescription)")
    }
    let check: (status: Int32, output: String)
    do {
      check = try await run(
        script: "placed", in: scripts, on: host, driver: driver, input: nil,
        arguments: [placed.path, socket, handOff ? "1" : "0"])
    } catch {
      if placed.staged { try? await driver.settleDaemon(placed.path, keep: false, on: host) }
      guard hasDaemon, case Error.transportFailed(let detail) = error else { throw error }
      return .keptOlder("the install did not finish: \(detail)")
    }
    let outcome = parseInstall(check.output).outcome.first
    let keep = ["installed", "handed-off", "current", "kept-older"].contains(outcome)
    if placed.staged {
      do {
        try await driver.settleDaemon(placed.path, keep: keep, on: host)
      } catch  where keep {
        // The daemon may run from the staged file now, and does until it next starts, when the
        // older one does and the next connect places this one again.
        return .keptOlder("the daemon was not moved into place: \(error.localizedDescription)")
      } catch {}
    }
    return try installed(after: check, hasDaemon: hasDaemon)
  }

  /// Puts `bundle`'s terminfo and shell integration at `directory` on the host, unless the probe
  /// found this build's set there already (#239). A failure here is logged in the outcome and
  /// never fails the connect: the host's panes run without the integration, as they did before.
  ///
  /// The set is what `CHECKSUMS` lists, plus `CHECKSUMS` itself, and its hash is the set's key: it
  /// changes with the files, so a Ghostty pin bump that changes them pushes them again.
  private static func ensureResources(
    _ bundle: URL?, installed: String?, directory: String, on host: HostID,
    driver: any HostDriver, scripts: ScriptLocator
  ) async -> Outcome.Resources? {
    guard let bundle else { return nil }
    if installed == "unknown" { return .notPushed("the host has no sha256sum") }
    do {
      let (digest, files) = try await runBlocking { () throws -> (String, [(String, Data)]) in
        let manifest = bundle.appendingPathComponent("CHECKSUMS")
        let paths = try String(contentsOf: manifest, encoding: .utf8)
          .split(whereSeparator: \.isNewline)
          .compactMap { line in line.range(of: "  ").map { String(line[$0.upperBound...]) } }
        let files = try (paths + ["CHECKSUMS"]).map { path in
          (path, try Data(contentsOf: bundle.appendingPathComponent(path)))
        }
        return (try Self.digest(of: manifest), files)
      }
      if installed == digest { return .current }
      let result = try await run(
        script: "resources", in: scripts, on: host, driver: driver,
        input: files.reduce(into: Data()) { $0 += $1.1 },
        arguments: [directory] + files.flatMap { [String($0.1.count), $0.0] })
      let outcome = parseInstall(result.output).outcome
      guard outcome.first == "installed" else {
        return .notPushed(
          outcome.isEmpty
            ? "the push said nothing (exit \(result.status))"
            : outcome.joined(separator: " "))
      }
      return .pushed
    } catch {
      return .notPushed(error.localizedDescription)
    }
  }

  /// An install outcome the script ended on, in words a person can act on; the raw words are in
  /// the log line either way.
  private static func describe(_ outcome: [String]) -> String {
    switch outcome.first {
    case "does-not-run": return "the bundled daemon does not run on this host"
    case "truncated": return "the push arrived incomplete"
    case "no-sha256sum": return "the host has no sha256sum"
    case "write-failed": return "could not write beside the socket"
    default: return outcome.joined(separator: " ")
    }
  }

  // MARK: - The far side

  struct ProbeReport: Equatable {
    enum HandOff: Equatable {
      case off
      case noSocket
      /// The installed binary is not this build, so the install decides.
      case notAsked
      /// `workroomd hand-off`'s exit status and first line.
      case answered(Int32, String)
    }
    let system: String
    let architecture: String
    /// SHA-256 of the installed binary, `unknown` for a host without `sha256sum`, or nil for
    /// none. A host that cannot hash is not pushed to (`ensure` keeps what is there): the install
    /// would refuse the push for the same reason.
    let installed: String?
    /// The hash of the Ghostty resource set there, `unknown`, or nil for none (#239).
    var resources: String? = nil
    let handOff: HandOff
    /// The installed daemon's build number (`workroomd protocol`'s `build-number`), or nil when there
    /// is none, it predates build numbers, or it would not run (#255).
    var build: UInt64? = nil
    /// The installed daemon's daemon build (`protocol`'s `daemon-build`, #680), or nil when it
    /// states none or would not run.
    var daemonBuild: String? = nil
    /// No daemon there, but a pre-#525 `wr-agent` is: an older Nightly's host (`olderLayout`).
    var former = false
    /// A Workroom skill's marker is in the host's `~/.claude` or `~/.codex` (#697), so a removal
    /// has something to look at. The binary judges what is Workroom's; this only saves the exec.
    var workroomSkill = false
  }

  /// The probe's eight lines. Anything not prefixed `WRB ` is whatever the host's shell startup
  /// printed, and skipped.
  static func parseProbe(_ output: String) throws -> ProbeReport {
    let fields = reports(in: output)
    guard let host = fields["host"], host.count >= 2 else {
      throw Error.transportFailed(
        "no report from the host: "
          + output.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    let installed = fields["installed"]?.first
    let handOff: ProbeReport.HandOff
    let answer = fields["hand-off"] ?? []
    switch answer.first {
    case "off": handOff = .off
    case "no-socket": handOff = .noSocket
    // No line at all: a probe cut short before its last line, which `ensure` fails on its status.
    case "none", nil: handOff = .notAsked
    case let word?:
      guard let status = Int32(word) else {
        throw Error.transportFailed("the probe's hand-off line was cut short: \(word)")
      }
      handOff = .answered(status, answer.dropFirst().joined(separator: " "))
    }
    let resources = fields["resources"]?.first
    return ProbeReport(
      system: host[0], architecture: host[1],
      installed: installed == nil || installed == "none" ? nil : installed,
      resources: resources == "none" ? nil : resources, handOff: handOff,
      build: fields["build"]?.first.flatMap { UInt64($0) },
      daemonBuild: fields["daemon-build"]?.first.flatMap {
        ["none", "unknown"].contains($0) ? nil : $0
      },
      former: fields["former"]?.first == "yes",
      workroomSkill: fields["skill"]?.first == "yes")
  }

  /// The install's outcome words, and whether the supervisor started the daemon (nil when that was
  /// not in question).
  public static func parseInstall(_ output: String) -> (outcome: [String], serving: Bool?) {
    let fields = reports(in: output)
    let serving: Bool? = fields["serving"].map { $0.first == "yes" }
    return (fields["outcome"] ?? [], serving)
  }

  private static func reports(in output: String) -> [String: [String]] {
    var fields: [String: [String]] = [:]
    for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("WRB ") {
      let words = line.dropFirst(4).split(separator: " ").map(String.init)
      guard let key = words.first else { continue }
      fields[key] = Array(words.dropFirst())
    }
    return fields
  }

  /// Runs a bundled script on the host through the driver, as `sh -c '<script>' <name> <args>`.
  private static func run(
    script name: String, in scripts: ScriptLocator, on host: HostID, driver: any HostDriver,
    input: Data?, arguments: [String]
  ) async throws -> (status: Int32, output: String) {
    let command = (["sh", "-c", try script(named: name, in: scripts), name] + arguments)
      .map(PosixShell.quoted).joined(separator: " ")
    // The daemon's start must outlive its own login, whatever else shares a connection.
    let stream =
      name == "start"
      ? try await driver.execIndependently(command, on: host)
      : try await driver.exec(command, on: host)
    let result: (status: Int32, output: String)
    do {
      result = try await stream.communicate(input, timeout: timeout)
    } catch HostConnectionError.serviceUnavailable(let detail) {
      throw Error.transportFailed(detail)
    }
    // No report at all is the transport's failure, not the script's (the scripts print one before
    // anything else can go wrong): ssh refused the host key, or the link died mid-exchange. Its
    // stderr says which. One failure, classified one way, however far the exchange got.
    guard result.output.contains("WRB ") else {
      let said = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
      throw Error.transportFailed(
        said.isEmpty ? "\(name) got no answer from the host (exit \(result.status))" : said)
    }
    return result
  }

  /// The far-side script `name` (`probe`, `install`, `placed`, `resources`, `start`), found by
  /// `scripts`: the app's bundle holds them under `daemon-bootstrap`.
  public static func script(named name: String, in scripts: ScriptLocator) throws -> String {
    guard let url = scripts(name) else { throw Error.missingScript(name) }
    return try String(contentsOf: url, encoding: .utf8)
  }

  /// SHA-256 of a bundled binary, as the host's `sha256sum` prints it. Not cached: an update
  /// swaps the bundle under a running app, and 11 MB hashes in a few milliseconds.
  public static func digest(of url: URL) throws -> String {
    digest(of: try Data(contentsOf: url))
  }

  public static func digest(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  /// A daemon binary's daemon build (#680), read out of its bytes as `buildNumber(in:)` reads its
  /// build number: the marker `WORKROOMD-DAEMON-BUILD:<hex>;` (`handoff::DAEMON_BUILD_MARKER`), the
  /// first complete one. Nil for a binary with none, which is a different daemon from any.
  public static func daemonBuild(in data: Data) -> String? {
    let marker = Data("WORKROOMD-DAEMON-BUILD:".utf8)
    var searched = data.startIndex..<data.endIndex
    while let found = data.range(of: marker, in: searched) {
      let start = found.upperBound
      let hex = data[start...].prefix(129).prefix { byte in
        (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) || (0x41...0x46).contains(byte)
      }
      let end = data.index(start, offsetBy: hex.count)
      if !hex.isEmpty, hex.count <= 128, end < data.endIndex, data[end] == UInt8(ascii: ";") {
        return String(decoding: hex, as: UTF8.self)
      }
      searched = start..<data.endIndex
    }
    return nil
  }

  /// The build number a bundled daemon was built with, read out of its bytes rather than by running
  /// it: the bundled daemons are Linux binaries the Mac cannot run. The daemon keeps it as the
  /// marker `WORKROOMD-BUILD:<number>;` (`handoff::BUILD_MARKER`). The first match that reads as one
  /// counts: the prefix alone can sit ahead of it in a linked binary. 0 when there is none, which
  /// orders below every numbered build.
  public static func buildNumber(in data: Data) -> UInt64 {
    let marker = Data("WORKROOMD-BUILD:".utf8)
    var searched = data.startIndex..<data.endIndex
    while let found = data.range(of: marker, in: searched) {
      let start = found.upperBound
      let digits = data[start...].prefix { (0x30...0x39).contains($0) }
      let end = data.index(start, offsetBy: digits.count)
      if !digits.isEmpty, end < data.endIndex, data[end] == UInt8(ascii: ";") {
        return UInt64(String(decoding: digits, as: UTF8.self)) ?? 0
      }
      searched = start..<data.endIndex
    }
    return 0
  }
}
