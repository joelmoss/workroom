import Foundation
import Synchronization
import WorkroomDomain
import WorkroomSystem

extension ScriptTrust {
  /// Where its bytes came from, for a person, as the CLI words it (`Script.OriginLabel`). The app
  /// hands over only a remote workroom's copies.
  var originLabel: String {
    switch origin {
    case "base": "from the base commit"
    case "workroom": "in the workroom"
    case "stdin": "for the remote workroom"
    default: "in the project's root"
    }
  }

  /// `text` as a person must read it before approving it, as the CLI's prompt shows it
  /// (`visibleText`): a control or invisible character (an escape, a carriage return, a bidi
  /// override, a zero-width space) is written out as `\u{…}`, so the script can't hide or reorder
  /// what it runs. Newlines and tabs stay.
  var visibleText: String {
    var shown = ""
    for scalar in text.unicodeScalars {
      if scalar == "\n" || scalar == "\t" {
        shown.unicodeScalars.append(scalar)
      } else if scalar.properties.generalCategory == .control
        || scalar.properties.generalCategory == .format
      {
        shown += "\\u{" + String(format: "%04x", scalar.value) + "}"
      } else {
        shown.unicodeScalars.append(scalar)
      }
    }
    return shown
  }
}

/// A home folder for `workroom skill`, with the only coding-agent variables it is to see.
struct SkillHome: Sendable {
  let path: String
  let variables: [String: String]
}

private struct CLIResult {
  let stdout: Data
  let stderr: String
  let exitCode: Int32
  /// The timeout fired and we `terminate()`d the child.
  let timedOut: Bool
  /// The child was killed by a signal (`terminationReason == .uncaughtSignal`) rather than
  /// exiting normally — e.g. our own timeout's SIGTERM, or a SIGTERM the system delivers around
  /// sleep/wake. `exitCode` is then the *signal number* (SIGTERM = 15), NOT a CLI exit status.
  let signaled: Bool
}

/// Lock-guarded state shared across the drain/timeout/termination callbacks. A
/// reference type so the @Sendable closures capture an immutable `let` and mutate
/// through it, rather than capturing mutable vars (a data race under Swift 6).
private final class RunState: @unchecked Sendable {
  private let lock = NSLock()
  private var _stdout = Data()
  private var _finished = false
  private var _timedOut = false

  func setStdout(_ d: Data) {
    lock.lock()
    _stdout = d
    lock.unlock()
  }
  func markFinished() {
    lock.lock()
    _finished = true
    lock.unlock()
  }
  func markTimedOut() {
    lock.lock()
    _timedOut = true
    lock.unlock()
  }
  var isFinished: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _finished
  }
  var timedOut: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _timedOut
  }
  var stdout: Data {
    lock.lock()
    defer { lock.unlock() }
    return _stdout
  }
}

/// A task's cancellation, handed to the process it started: `fire` runs the action `onFire`
/// registered, whichever of the two comes first (a task can be cancelled before its child runs).
private final class CancelSignal: Sendable {
  private struct State {
    var fired = false
    var action: (@Sendable () -> Void)?
  }
  private let state = Mutex(State())

  func fire() {
    let action = state.withLock { s -> (@Sendable () -> Void)? in
      s.fired = true
      return s.action
    }
    action?()
  }

  func onFire(_ action: @escaping @Sendable () -> Void) {
    let fired = state.withLock { s -> Bool in
      s.action = action
      return s.fired
    }
    if fired { action() }
  }
}

/// Reads stderr incrementally, splitting on newlines so NDJSON log events surface
/// live (rather than only after the process exits). It also keeps the raw bytes for
/// the fallback error path (a non-zero exit without a decodable stdout envelope).
/// `@unchecked Sendable` because the file handle's readability callbacks are
/// serialized, and the lock guards the buffers regardless.
///
/// Both buffers are capped at `limit`: a clone has no timeout, so a git server that streams
/// progress forever would otherwise grow them until the app ran out of memory. `raw` keeps the
/// newest bytes, the end of stderr being where a failure says why; a line longer than the cap is
/// no NDJSON event the CLI writes, so it is dropped through to its newline.
private final class StderrCollector: @unchecked Sendable {
  private static let limit = 1 << 20
  private let lock = NSLock()
  private var raw = Data()
  private var pending = Data()
  /// Skipping the rest of an over-long line, up to and including its newline.
  private var discarding = false
  private let onEvent: ((StreamEvent) -> Void)?

  init(onEvent: ((StreamEvent) -> Void)?) { self.onEvent = onEvent }

  func consume(_ data: Data) {
    lock.lock()
    raw.append(data)
    if raw.count > Self.limit { raw.removeFirst(raw.count - Self.limit) }
    var events: [StreamEvent] = []
    if onEvent != nil {
      pending.append(data)
      while let nl = pending.firstIndex(of: 0x0A) {
        let line = Data(pending[pending.startIndex..<nl])
        pending = Data(pending[(nl + 1)...])
        if discarding {
          discarding = false
          continue
        }
        if let event = try? JSONDecoder().decode(StreamEvent.self, from: line) {
          events.append(event)
        }
      }
      if pending.count > Self.limit {
        pending = Data()
        discarding = true
      }
    }
    lock.unlock()
    if let onEvent { events.forEach(onEvent) }
  }

  /// Decoded leniently: the cap can cut `raw` partway through a multi-byte character.
  var rawString: String {
    lock.lock()
    defer { lock.unlock() }
    return String(decoding: raw, as: UTF8.self)
  }
}

/// The subset of `WorkroomCLI` that `AppStore` drives, expressed as a protocol so
/// tests can inject a fake (issue #103). `WorkroomCLI` is the production conformer;
/// `bundledBinaryURL` and the process plumbing stay concrete (not used by AppStore).
protocol WorkroomCLIProtocol: Sendable {
  func list(warnings: String, project: String?) async throws -> ListResponse
  func addProject(_ path: String, create: Bool) async throws -> String
  /// Clones `url` into `path` and registers the clone (#620), handing `onLog` each line of git's
  /// progress as it arrives. It has no timeout; cancelling the calling task cancels the clone, and
  /// it returns once the CLI has put the destination back as it found it, or has been killed for
  /// taking more than 5 seconds to. Returns the canonical path the CLI registered.
  func cloneProject(_ url: String, into path: String, onLog: @escaping @Sendable (String) -> Void)
    async throws -> String
  func create(
    project: String,
    onLog: (@Sendable (String) -> Void)?,
    onReady: (@Sendable (_ name: String, _ path: String, _ hasSetup: Bool) -> Void)?
  ) async throws -> CreateResponse
  /// `create`, handing `onEvent` every event the CLI streams, as it arrives (#483): each step as it
  /// changes, each log line with its step, and "created" (with the fetch warning, so a setup script
  /// that then fails doesn't lose it) once the workroom exists.
  func create(project: String, onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws
    -> CreateResponse
  /// `create`, with `skipSetup` neither judging nor running the setup script (Continue Without
  /// Script, for one this Mac has not approved), and `start` saying where it starts when the main
  /// checkout has work the remote's copy of the base branch lacks; `.ask` stops on that work with
  /// `localWorkLeftOut`, and nil leaves it to the CLI (origin, with a warning). `startCommit`, an
  /// answer to a create question, starts from the start point it was asked at, fetching nothing
  /// (ADR 0059).
  func create(
    project: String, skipSetup: Bool, start: CreationStart?, startCommit: String?,
    onEvent: @escaping @Sendable (StreamEvent) -> Void
  ) async throws -> CreateResponse
  func delete(name: String, project: String, onLog: (@Sendable (String) -> Void)?) async throws
  /// `delete`, with `skipTeardown` running no teardown script: Delete Anyway, after it failed.
  func delete(
    name: String, project: String, skipTeardown: Bool, onLog: (@Sendable (String) -> Void)?
  ) async throws
  func deleteProject(
    _ path: String, withWorkrooms: Bool, fromDisk: Bool, onLog: (@Sendable (String) -> Void)?
  ) async throws -> [URL]
  /// `deleteProject`, with `skipTeardown` running no workroom's teardown script.
  func deleteProject(
    _ path: String, withWorkrooms: Bool, fromDisk: Bool, skipTeardown: Bool,
    onLog: (@Sendable (String) -> Void)?
  ) async throws -> [URL]
  func setHost(project: String, workroom: String?, descriptor: Data?) async throws
  /// Sets the branch a project's new workrooms start from; nil clears it.
  func setBaseBranch(project: String, branch: String?) async throws
  /// Sets the app-wide base branch for projects that name none; nil clears it.
  func setGlobalBaseBranch(_ branch: String?) async throws
  func createRemote(project: String, hostPath: String, descriptor: Data) async throws
    -> CreateResponse
  func createRemote(project: String, hostParent: String, descriptor: Data) async throws
    -> CreateResponse
  func claimProvisioned(from shared: String, provisioner: String) async throws
  /// Writes the project's included files (#367) to a tar at `output`, for a remote workroom's host.
  func includeArchive(project: String, output: String) async throws -> IncludeArchive
  /// The scripts `project` would run next, judged against this Mac's approvals (#363), with the
  /// setup script at `base` after a fetch (`origin/<branch>`, or "" for origin's default): the
  /// branch a remote create checks out, which can differ from a local create's. With
  /// `devcontainer`, the devcontainer.json a container create would use is judged too (#308).
  func trustStatus(project: String, base: String, devcontainer: Bool) async throws -> TrustStatus
  /// Judges `text` as `project`'s script `name` (`workroom_setup`, `workroom_teardown`): a host's
  /// copy, which the CLI can't read itself.
  func judgeScript(_ name: String, text: Data, project: String) async throws -> ScriptTrust
  /// Approves `text` as `project`'s script `name`: the bytes the user was shown.
  func trustScript(_ name: String, text: Data, project: String) async throws
}

/// Fakes that never meet a remote workroom need not implement its two calls.
extension WorkroomCLIProtocol {
  /// Fakes that never clone need not implement it.
  func cloneProject(_ url: String, into path: String, onLog: @escaping @Sendable (String) -> Void)
    async throws -> String
  {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "cloneProject is not faked")
  }

  /// Fakes that never see Delete Anyway need not implement it: it is a plain delete there.
  func delete(
    name: String, project: String, skipTeardown: Bool, onLog: (@Sendable (String) -> Void)?
  ) async throws {
    try await delete(name: name, project: project, onLog: onLog)
  }

  /// Fakes that never skip a script or meet local work need not implement it: it is a plain create
  /// there.
  func create(
    project: String, skipSetup: Bool, start: CreationStart?, startCommit: String?,
    onEvent: @escaping @Sendable (StreamEvent) -> Void
  ) async throws -> CreateResponse {
    try await create(project: project, onEvent: onEvent)
  }

  func deleteProject(
    _ path: String, withWorkrooms: Bool, fromDisk: Bool, skipTeardown: Bool,
    onLog: (@Sendable (String) -> Void)?
  ) async throws -> [URL] {
    try await deleteProject(path, withWorkrooms: withWorkrooms, fromDisk: fromDisk, onLog: onLog)
  }

  /// Fakes that report no steps need not implement it: their log lines and "created" become events.
  func create(project: String, onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws
    -> CreateResponse
  {
    try await create(
      project: project,
      onLog: {
        onEvent(
          StreamEvent(type: "log", phase: "setup", text: $0, name: nil, path: nil, setup: nil))
      },
      onReady: { name, path, setup in
        onEvent(
          StreamEvent(type: "created", phase: nil, text: nil, name: name, path: path, setup: setup))
      })
  }

  func setHost(project: String, workroom: String?, descriptor: Data?) async throws {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "setHost is not faked")
  }

  func createRemote(project: String, hostPath: String, descriptor: Data) async throws
    -> CreateResponse
  {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "createRemote is not faked")
  }

  func createRemote(project: String, hostParent: String, descriptor: Data) async throws
    -> CreateResponse
  {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "createRemote parent is not faked")
  }

  func claimProvisioned(from shared: String, provisioner: String) async throws {}

  func includeArchive(project: String, output: String) async throws -> IncludeArchive {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "includeArchive is not faked")
  }

  func setBaseBranch(project: String, branch: String?) async throws {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "setBaseBranch is not faked")
  }

  func setGlobalBaseBranch(_ branch: String?) async throws {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "setGlobalBaseBranch is not faked")
  }

  func trustStatus(project: String, base: String, devcontainer: Bool) async throws -> TrustStatus {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "trustStatus is not faked")
  }

  func judgeScript(_ name: String, text: Data, project: String) async throws -> ScriptTrust {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "judgeScript is not faked")
  }

  func trustScript(_ name: String, text: Data, project: String) async throws {
    throw WorkroomCLIError.cli(kind: "Unsupported", message: "trustScript is not faked")
  }
}

/// Drives the bundled `workroom` binary over its `--json` contract. All work runs
/// off the main thread. Mutations are rare and one-shot; the binary itself forks to
/// git, so the subprocess spawn is negligible.
final class WorkroomCLI: WorkroomCLIProtocol {
  static let shared = WorkroomCLI()
  private init() {}

  // MARK: Public API

  func list(warnings: String = "fast", project: String? = nil) async throws -> ListResponse {
    var args = ["list", "--json", "--warnings=\(warnings)"]
    if let project { args += ["--project", project] }
    let result = try await run(args, timeout: warnings == "full" ? 15 : 5)
    return try decode(ListResponse.self, from: result)
  }

  /// Moves the remote workrooms and bases this build made out of the config at `shared` and into
  /// its own (`configPath`). Idempotent: one an earlier launch left half-moved is finished.
  func claimProvisioned(from shared: String, provisioner: String) async throws {
    try throwIfError(
      try await run(
        ["claim-provisioned", "--json", "--from", shared, "--provisioner", provisioner],
        timeout: 5))
  }

  /// The config a Dev build keeps for itself, beside its sessions, so a workroom it creates never
  /// shows in Release or Nightly, nor theirs in it. Nil for those two, which share the CLI's own
  /// (`sharedConfigPath`). Every Dev build has its own, a workroom's included. Under `home`'s
  /// Application Support when given (`launchHome`), else the user's own.
  static func configPath(
    bundleID: String? = Bundle.main.bundleIdentifier, home: String? = launchHome
  ) -> String? {
    let dev = "com.developwithstyle.workroom.dev"
    guard let bundleID, bundleID == dev || bundleID.hasPrefix(dev + ".") else { return nil }
    let support =
      home.map { URL(fileURLWithPath: $0).appendingPathComponent("Library/Application Support") }
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return support.appendingPathComponent("Workroom/\(bundleID)/config.json").path
  }

  /// The `HOME` a UI-test or fixture launch was given, nil for any other launch. Application
  /// Support is found from the user's record, not `HOME`, so without it a fixture launched with a
  /// throwaway `HOME` would still keep its config in the developer's real Library.
  static var launchHome: String? {
    guard AppEnvironment.isUILaunch,
      let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/")
    else { return nil }
    return home
  }

  /// What tells a `workroom` in a pane which daemon, pane, `workroom` and config are its own. An
  /// app started from another Workroom's terminal (`make app-run`, `open` in a pane) inherits that
  /// one's, which would reach every shell it starts without a daemon, and the daemon it starts.
  static let inheritedPaneVariables = [
    "WORKROOM_DAEMON", "WORKROOM_PANE", "WORKROOM_BIN_DIR", "WORKROOM_CONFIG",
  ]

  /// Drops what this process inherited of `inheritedPaneVariables`, then names its own config
  /// (`configPath`), if it keeps one. Its daemon names itself and its `workroom` to each pane it
  /// holds (`WORKROOM_DAEMON`, `WORKROOM_PANE`, `WORKROOM_BIN_DIR`); a shell with no daemon gets
  /// none. `unsetenv`/`setenv` are safe only from `WorkroomApp.init`, before other threads read
  /// the environment.
  static func ownEnvironment(
    config: String? = configPath(),
    unset: (String) -> Void = { unsetenv($0) },
    set: (String, String) -> Void = { setenv($0, $1, 1) }
  ) {
    for name in inheritedPaneVariables { unset(name) }
    if let config { set("WORKROOM_CONFIG", config) }
  }

  /// The config Release and Nightly share, and the CLI uses outside the app.
  static var sharedConfigPath: String {
    CLIConfig.defaultPath(home: NSHomeDirectory())
  }

  /// Stores `descriptor` as the host descriptor of `project`, or of its `workroom` (#252), or
  /// clears it when `descriptor` is nil. The app owns the descriptor's schema; the CLI stores it
  /// verbatim and never creates an entry for it.
  func setHost(project: String, workroom: String? = nil, descriptor: Data?) async throws {
    var args = ["host"]
    if let descriptor {
      args += ["set", String(decoding: descriptor, as: UTF8.self)]
    } else {
      args.append("clear")
    }
    args += ["--json", "--project", project]
    if let workroom { args += ["--workroom", workroom] }
    try throwIfError(try await run(args, timeout: 5))
  }

  func setBaseBranch(project: String, branch: String?) async throws {
    let args =
      (branch.map { ["base", "set", $0] } ?? ["base", "clear"]) + ["--json", "--project", project]
    try throwIfError(try await run(args, timeout: 5))
  }

  /// Sets the app-wide base branch for projects that name none; nil clears it.
  func setGlobalBaseBranch(_ branch: String?) async throws {
    let args = (branch.map { ["base", "set", $0] } ?? ["base", "clear"]) + ["--json", "--global"]
    try throwIfError(try await run(args, timeout: 5))
  }

  /// Installs, or removes, the Workroom skill for Claude Code and Codex (#697) for `home`
  /// (`workroom skill`), saying what became of each. `variables` are the only `CLAUDE_CONFIG_DIR`
  /// and `CODEX_HOME` it sees: the app's own are never passed on.
  func workroomSkill(install: Bool, home: String, variables: [String: String]) async throws
    -> WorkroomSkillReport
  {
    let result = try await run(
      ["skill", install ? "install" : "remove", "--json"], timeout: 30,
      home: SkillHome(path: home, variables: variables))
    return try decode(WorkroomSkillReport.self, from: result)
  }

  /// Installs, or removes, Claude Code's resume hook (#828) in each Claude profile under `home`
  /// (`workroom resume-hook`), saying what became of each profile's `settings.json`. `variables`
  /// are the only `CLAUDE_CONFIG_DIR` it sees: the app's own is never passed on.
  func claudeResumeHook(install: Bool, home: String, variables: [String: String]) async throws
    -> ClaudeResumeHookReport
  {
    let result = try await run(
      ["resume-hook", install ? "install" : "remove", "--json"], timeout: 30,
      home: SkillHome(path: home, variables: variables))
    return try decode(ClaudeResumeHookReport.self, from: result)
  }

  /// Runs `workroom agent-hooks <arguments> --json` (#768, #769) for `home`: installs, removes or
  /// reports Workroom's hooks for Claude Code and Codex, saying what became of each profile.
  /// `variables` are the only `CLAUDE_CONFIG_DIR` and `CODEX_HOME` it sees. The CLI bounds its own
  /// run at 240 s, holding a lock while it works, so this waits longer than that rather than cut it
  /// off partway.
  func agentHooks(_ arguments: [String], home: String, variables: [String: String]) async throws
    -> AgentHooksReport
  {
    let result = try await run(
      ["agent-hooks"] + arguments + ["--json"], timeout: 300,
      home: SkillHome(path: home, variables: variables))
    return try decode(AgentHooksReport.self, from: result)
  }

  /// Restarts this Mac's session daemon on `socket` (`workroom daemon restart`), keeping its
  /// terminals when it can. Without `endSessions` a daemon that can't keep them is left running,
  /// and this throws `WorkroomCLIError.sessionsWouldEnd`; with it the daemon is restarted anyway.
  /// Bounded well past a hand-off's own worst case (`DaemonHandOff.timeout`) and a new daemon's
  /// start.
  func daemonRestart(socket: String, endSessions: Bool) async throws -> DaemonRestartReport {
    let result = try await run(
      ["daemon", "restart"] + (endSessions ? ["--end-sessions"] : [])
        + ["--socket", socket, "--json"], timeout: Self.daemonRestartTimeout)
    return try decode(DaemonRestartReport.self, from: result)
  }

  static let daemonRestartTimeout: TimeInterval = 60

  /// Registers a remote workroom the app is about to make (#253) under a new name, with
  /// `descriptor` as its host descriptor and `hostPath` its checkout on the host. Nothing is made on
  /// this Mac.
  func createRemote(project: String, hostPath: String, descriptor: Data) async throws
    -> CreateResponse
  {
    let result = try await run(
      [
        "create", "--json", "--no-editor", "--project", project, "--host",
        String(decoding: descriptor, as: UTF8.self), "--host-path", hostPath,
      ], timeout: 10)
    return try decode(CreateResponse.self, from: result)
  }

  func createRemote(project: String, hostParent: String, descriptor: Data) async throws
    -> CreateResponse
  {
    let result = try await run(
      [
        "create", "--json", "--no-editor", "--project", project, "--host",
        String(decoding: descriptor, as: UTF8.self), "--host-parent", hostParent,
      ], timeout: 10)
    return try decode(CreateResponse.self, from: result)
  }

  /// Writes `project`'s included files (#367) to a tar at `output`. Bounded as a create is: an
  /// archive that takes longer is a failed copy, which the create reports as a warning.
  func includeArchive(project: String, output: String) async throws -> IncludeArchive {
    let result = try await run(
      ["include-archive", "--json", "--project", project, "--output", output], timeout: 600)
    return try decode(IncludeArchive.self, from: result)
  }

  /// `trust status`, which fetches the project's base as a create does, so it gets a create's
  /// environment and bound.
  func trustStatus(project: String, base: String, devcontainer: Bool) async throws -> TrustStatus {
    await ShellEnvironment.refresh()
    let result = try await run(
      ["trust", "status", "--json", "--project", project, "--base", base]
        + (devcontainer ? ["--devcontainer"] : []), timeout: 120, userInitiated: true)
    return try decodeTrust(TrustStatus.self, from: result)
  }

  func judgeScript(_ name: String, text: Data, project: String) async throws -> ScriptTrust {
    let result = try await run(
      ["trust", "status", "--json", "--project", project, "--stdin", name], timeout: 15,
      stdin: text)
    guard let script = try decodeTrust(TrustStatus.self, from: result).scripts.first else {
      throw WorkroomCLIError.decodeFailed(raw: String(decoding: result.stdout, as: UTF8.self))
    }
    return script
  }

  func trustScript(_ name: String, text: Data, project: String) async throws {
    try throwIfError(
      try await run(
        ["trust", "--json", "--project", project, "--stdin", name], timeout: 15, stdin: text))
  }

  /// `trust status`'s answer: exit 1 is "not every script is approved", with the same payload as
  /// exit 0's.
  private func decodeTrust<T: Decodable>(_ type: T.Type, from result: CLIResult) throws -> T {
    if result.exitCode == 1, !result.timedOut, !result.signaled,
      let answer = try? JSONDecoder().decode(type, from: result.stdout)
    {
      return answer
    }
    return try decode(type, from: result)
  }

  /// Registers a project. With `create`, the CLI creates and git-initializes the
  /// directory if it does not already exist (issue #103); otherwise the path must
  /// already be a Git repo. Returns the canonical path the CLI registered (used
  /// to select the project after a reload). The git init + initial commit can take
  /// a moment, so the timeout is generous.
  func addProject(_ path: String, create: Bool) async throws -> String {
    var args = ["add-project", path, "--json"]
    if create { args.append("--create") }
    let result = try await run(args, timeout: 60)
    return try decode(AddProjectResponse.self, from: result).path
  }

  /// `add-project --clone`. `userInitiated`, so git sees the login shell's environment: its
  /// `SSH_AUTH_SOCK` and credential helpers are how a clone signs in, since git can't prompt.
  func cloneProject(_ url: String, into path: String, onLog: @escaping @Sendable (String) -> Void)
    async throws -> String
  {
    let result = try await run(
      ["add-project", path, "--clone", url, "--json"], timeout: nil, userInitiated: true,
      cancellable: true,
      onEvent: { event in
        if event.type == "log", let text = event.text { onLog(text) }
      })
    return try decode(AddProjectResponse.self, from: result).path
  }

  /// Creates a workroom. `onReady(name, path, hasSetup)` fires when the workroom exists
  /// but setup is still running — `hasSetup` reports whether a setup script will run, so
  /// the caller can block on its log. `onLog` streams setup output lines as they arrive.
  @discardableResult
  func create(
    project: String,
    onLog: (@Sendable (String) -> Void)? = nil,
    onReady: (@Sendable (_ name: String, _ path: String, _ hasSetup: Bool) -> Void)? = nil
  ) async throws -> CreateResponse {
    try await create(project: project) { event in
      switch event.type {
      case "log": if let text = event.text { onLog?(text) }
      case "created":
        if let name = event.name, let path = event.path {
          onReady?(name, path, event.setup ?? false)
        }
      default: break
      }
    }
  }

  func create(project: String, onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws
    -> CreateResponse
  {
    try await create(
      project: project, skipSetup: false, start: nil, startCommit: nil, onEvent: onEvent)
  }

  func create(
    project: String, skipSetup: Bool, start: CreationStart?, startCommit: String?,
    onEvent: @escaping @Sendable (StreamEvent) -> Void
  ) async throws -> CreateResponse {
    // Setup scripts run inside this call, so resolve the user's environment first — freshly, in
    // case a tool was installed or a dotfile edited since launch. Usually already warm: the New
    // Workroom dialog kicks the same single-flighted probe when it opens.
    await ShellEnvironment.refresh()
    var args = ["create", "--json", "--no-editor", "--project", project]
    if skipSetup { args.append("--skip-setup") }
    if let start { args += ["--start", start.rawValue] }
    if let startCommit { args += ["--start-commit", startCommit] }
    let result = try await run(args, timeout: 600, userInitiated: true, onEvent: onEvent)
    return try decode(CreateResponse.self, from: result)
  }

  func delete(name: String, project: String, onLog: (@Sendable (String) -> Void)? = nil)
    async throws
  {
    try await delete(name: name, project: project, skipTeardown: false, onLog: onLog)
  }

  func delete(
    name: String, project: String, skipTeardown: Bool, onLog: (@Sendable (String) -> Void)?
  ) async throws {
    await ShellEnvironment.refresh()  // a teardown script may run inside this call
    var args = ["delete", name, "--json", "--project", project, "--confirm", name]
    if skipTeardown { args.append("--skip-teardown") }
    let result = try await run(args, timeout: 600, userInitiated: true) { event in
      if event.type == "log", let text = event.text { onLog?(text) }
    }
    try throwIfError(result)
  }

  /// Removes a project from the config. Three modes (mutually exclusive on disk):
  /// - default (config-only): nothing on disk is touched (worktree dirs, branches, files stay).
  /// - `withWorkrooms`: also tears down every registered workroom (hard-deletes worktree dirs +
  ///   files; branches are always kept), streaming teardown output via `onLog`.
  /// - `fromDisk`: runs each workroom's teardown, drops the project from config, and RETURNS the
  ///   directories (project root first, then workrooms) for the app to move to the Bin — the CLI
  ///   never deletes them itself (issue #108). The returned `[URL]` is empty in the other modes.
  ///
  /// `--confirm` echoes the path (the type-to-confirm guard lives in the sheet; this just
  /// satisfies the CLI gate).
  /// Whether a `delete-project` in this mode will run per-workroom teardown scripts. Only the
  /// cascading modes do; plain config-only removal touches nothing on disk, so it must not pay for
  /// a shell probe. Keyed on the same condition as the timeout below, and factored out so the
  /// gating decision is testable without spawning the bundled binary.
  static func deleteProjectRunsScripts(withWorkrooms: Bool, fromDisk: Bool) -> Bool {
    withWorkrooms || fromDisk
  }

  @discardableResult
  func deleteProject(
    _ path: String, withWorkrooms: Bool, fromDisk: Bool, onLog: (@Sendable (String) -> Void)? = nil
  ) async throws -> [URL] {
    try await deleteProject(
      path, withWorkrooms: withWorkrooms, fromDisk: fromDisk, skipTeardown: false, onLog: onLog)
  }

  @discardableResult
  func deleteProject(
    _ path: String, withWorkrooms: Bool, fromDisk: Bool, skipTeardown: Bool,
    onLog: (@Sendable (String) -> Void)?
  ) async throws -> [URL] {
    var args = ["delete-project", path, "--json", "--confirm", path]
    if withWorkrooms { args.append("--with-workrooms") }
    if fromDisk { args.append("--from-disk") }
    if skipTeardown { args.append("--skip-teardown") }
    let runsScripts = Self.deleteProjectRunsScripts(
      withWorkrooms: withWorkrooms, fromDisk: fromDisk)
    if runsScripts { await ShellEnvironment.refresh() }
    let result = try await run(
      args, timeout: runsScripts ? 600 : 15, userInitiated: runsScripts
    ) { event in
      if event.type == "log", let text = event.text { onLog?(text) }
    }
    guard fromDisk else {
      try throwIfError(result)
      return []
    }
    let response = try decode(DeleteProjectResponse.self, from: result)
    return (response.trashPaths ?? []).map { URL(fileURLWithPath: $0) }
  }

  // MARK: Binary location

  /// The bundled `workroom` binary in Contents/Resources (NOT Contents/MacOS — "workroom"
  /// would collide with the "Workroom" app executable on the case-insensitive filesystem),
  /// or a dev fallback next to the running executable. Static so `CommandLineInstaller` can
  /// resolve the same binary when symlinking it into the user's PATH.
  static func bundledBinaryURL() throws -> URL {
    if let url = Bundle.main.url(forResource: "workroom", withExtension: nil) {
      return url
    }
    let exeDir = Bundle.main.bundleURL.deletingLastPathComponent()
    let candidate = exeDir.appendingPathComponent("workroom")
    if FileManager.default.isExecutableFile(atPath: candidate.path) {
      return candidate
    }
    throw WorkroomCLIError.binaryMissing
  }

  /// A pane's PATH as the app hands it to the attach client: this app's own CLI first, so
  /// `workroom` works in a plain fallback shell with nothing installed. A daemon's session puts
  /// the daemon's bin folder ahead of it (`WORKROOM_BIN_DIR`, #695). Nil when the app has no
  /// bundled CLI.
  static func panePath(
    cliDirectory: String? = try? bundledBinaryURL().deletingLastPathComponent().path,
    inheritedPath: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
  ) -> String? {
    guard let cliDirectory else { return nil }
    return inheritedPath.isEmpty ? cliDirectory : cliDirectory + ":" + inheritedPath
  }

  // MARK: Decoding

  private func decode<T: Decodable>(_ type: T.Type, from result: CLIResult) throws -> T {
    try throwIfError(result)
    do {
      return try JSONDecoder().decode(type, from: result.stdout)
    } catch {
      throw WorkroomCLIError.decodeFailed(raw: String(data: result.stdout, encoding: .utf8) ?? "")
    }
  }

  /// Inspects the result and throws if it represents a failure. The CLI writes one
  /// JSON envelope to stdout for both success and error; a non-zero exit means error.
  private func throwIfError(_ result: CLIResult) throws {
    // A child killed by a signal — our timeout's `terminate()` (SIGTERM), or a SIGTERM the
    // system delivers around sleep/wake — reports the *signal number* as `terminationStatus`,
    // not a CLI exit code. Surfacing that as "workroom exited with code 15" was wrong (15 ==
    // SIGTERM); treat it as a timeout so it isn't mistaken for a real CLI failure.
    if result.timedOut || result.signaled { throw WorkroomCLIError.timedOut }
    if result.exitCode == 0 { return }
    if let env = try? JSONDecoder().decode(Envelope.self, from: result.stdout),
      let error = WorkroomCLIError(envelope: env)
    {
      throw error
    }
    throw WorkroomCLIError.nonzero(code: result.exitCode, stderr: result.stderr)
  }

  // MARK: Process execution

  /// Runs the helper with `args`, draining stdout (read to end for the single JSON
  /// envelope) and stderr (read incrementally so `onLog` fires per NDJSON line as the
  /// script runs) concurrently, and enforcing a timeout. On timeout the process is
  /// terminated then killed.
  ///
  /// `userInitiated` selects the environment the child gets. The commands that run the user's own
  /// setup/teardown scripts get the full probed environment, so those scripts see the shell they
  /// were written against. Everything else (`list`, `add-project`) takes PATH only — a cheap,
  /// frequent read has no reason to carry the user's whole environment.
  ///
  /// `stdin` is written to the child's input and closed; without it the child reads the null
  /// device, never the app's own stdin.
  ///
  /// A nil `timeout` never times out. With `cancellable`, cancelling the calling task sends the
  /// child SIGTERM: the child is trusted to clean up and exit, and `run` returns only once it has,
  /// so a retry never races its cleanup. A child still running 5 seconds later gets SIGKILL, so a
  /// wedged one can't hold the caller forever; that one's cleanup may be left unfinished. Without
  /// `cancellable` (every command but a clone) a cancelled task still lets the child finish, so no
  /// script is cut off partway.
  ///
  /// `home`, when given, is the child's `HOME`, with only its coding-agent variables: the folder
  /// whose coding agents the Workroom skill is written for, a throwaway one in tests.
  private func run(
    _ args: [String], timeout: TimeInterval?, userInitiated: Bool = false, stdin: Data? = nil,
    cancellable: Bool = false, home: SkillHome? = nil, onEvent: ((StreamEvent) -> Void)? = nil
  ) async throws -> CLIResult {
    let url = try Self.bundledBinaryURL()
    guard cancellable else {
      return try await run(
        url: url, args, timeout: timeout, userInitiated: userInitiated, stdin: stdin,
        home: home, onEvent: onEvent, cancel: nil)
    }
    let cancel = CancelSignal()
    return try await withTaskCancellationHandler {
      try await run(
        url: url, args, timeout: timeout, userInitiated: userInitiated, stdin: stdin,
        home: home, onEvent: onEvent, cancel: cancel)
    } onCancel: {
      cancel.fire()
    }
  }

  private func run(
    url: URL, _ args: [String], timeout: TimeInterval?, userInitiated: Bool, stdin: Data?,
    home: SkillHome?, onEvent: ((StreamEvent) -> Void)?, cancel: CancelSignal?
  ) async throws -> CLIResult {
    try await withCheckedThrowingContinuation { continuation in
      let proc = Process()
      proc.executableURL = url
      proc.arguments = args

      var env: [String: String]
      if userInitiated {
        env = ShellEnvironment.environment()
      } else {
        env = ProcessInfo.processInfo.environment
        env["PATH"] = ShellEnvironment.path()
      }
      // The probed environment is the login shell's, which never had the app's.
      if let config = Self.configPath() { env["WORKROOM_CONFIG"] = config }
      env["GIT_TERMINAL_PROMPT"] = "0"
      env["GIT_OPTIONAL_LOCKS"] = "0"
      if let home {
        // The app's own coding-agent variables never reach it (a developer's may name their
        // real config): only the ones given.
        env["HOME"] = home.path
        for name in WorkroomSkill.variableNames { env[name] = nil }
        env.merge(home.variables.filter { WorkroomSkill.variableNames.contains($0.key) }) { $1 }
      }
      proc.environment = env

      let outPipe = Pipe()
      let errPipe = Pipe()
      proc.standardOutput = outPipe
      proc.standardError = errPipe
      let inPipe: Pipe? = stdin == nil ? nil : Pipe()
      proc.standardInput = inPipe ?? FileHandle.nullDevice

      let state = RunState()
      let collector = StderrCollector(onEvent: onEvent)
      let drain = DispatchGroup()

      drain.enter()
      DispatchQueue.global().async {
        state.setStdout(outPipe.fileHandleForReading.readDataToEndOfFile())
        drain.leave()
      }

      drain.enter()
      errPipe.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty {
          handle.readabilityHandler = nil  // EOF: pipe closed
          drain.leave()
          return
        }
        collector.consume(data)
      }

      // `nonisolated(unsafe)`: `DispatchWorkItem` isn't marked Sendable, but `cancel()` from the
      // termination handler is thread-safe by design.
      nonisolated(unsafe) let timeoutItem = DispatchWorkItem {
        guard !state.isFinished, proc.isRunning else { return }
        state.markTimedOut()
        proc.terminate()
        // NOTE: full process-group kill (also reaping git grandchildren)
        // would require launching via posix_spawn with setpgid; terminate() +
        // GIT_TERMINAL_PROMPT=0 is sufficient for the MVP.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
          if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
      }
      if let timeout {
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
      }

      proc.terminationHandler = { finishedProc in
        state.markFinished()
        timeoutItem.cancel()
        drain.wait()
        continuation.resume(
          returning: CLIResult(
            stdout: state.stdout,
            stderr: collector.rawString,
            exitCode: finishedProc.terminationStatus,
            timedOut: state.timedOut,
            signaled: finishedProc.terminationReason == .uncaughtSignal
          ))
      }

      do {
        try proc.run()
        // `nonisolated(unsafe)`: `Process` isn't Sendable, but `terminate()` is thread-safe.
        nonisolated(unsafe) let running = proc
        cancel?.onFire {
          guard running.isRunning else { return }
          running.terminate()
          // A CLI stuck past SIGTERM would hold the caller at "Cancelling…" for good.
          DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            if running.isRunning { kill(running.processIdentifier, SIGKILL) }
          }
        }
        if let inPipe, let stdin {
          DispatchQueue.global().async {
            let handle = inPipe.fileHandleForWriting
            // A child gone before it reads would otherwise raise SIGPIPE, which ends the app.
            _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? handle.write(contentsOf: stdin)
            try? handle.close()
          }
        }
      } catch {
        errPipe.fileHandleForReading.readabilityHandler = nil
        try? inPipe?.fileHandleForWriting.close()
        continuation.resume(throwing: error)
      }
    }
  }
}
