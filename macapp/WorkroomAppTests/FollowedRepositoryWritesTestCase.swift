import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// Commit, push, pull and fetch in the repository a terminal's inspector follows (#808): the same
/// Changes actions a workroom has, against a repository no project owns. Its registration with the
/// repository router lasts while some window follows it, and a write lands in the repository the
/// user acted on, never the one the terminal has moved to since. Real throwaway repositories and
/// local bare remotes; `gh` never runs.
@MainActor
class FollowedRepositoryWritesTestCase: XCTestCase {
  let projects = ProjectStore()
  let section = TerminalsSection()
  var scratch: URL!
  let router = RepositoryRouter.shared

  /// A watch that watches nothing: these tests drive every refresh themselves.
  final class NoWatcher: RepositoryWatching {
    func start(path: String) {}
    func stop() {}
  }

  /// `git` runs for real; `gh` answers as a repository with no GitHub remote.
  struct NoGitHubRunner: StatusCommandRunning {
    let real = StatusCommandRunner()
    func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
      async -> CommandResult
    {
      guard executable == "gh" else {
        return await real.run(executable, args, in: directory, timeout: timeout)
      }
      if args.first == "--version" {
        return CommandResult(
          stdout: "gh version 2.60.0 (2024-10-01)\n", stderr: "", exitCode: 0, timedOut: false)
      }
      if args.first == "auth" {
        return CommandResult(stdout: "", stderr: "", exitCode: 0, timedOut: false)
      }
      return CommandResult(
        stdout: "", stderr: "no git remotes found", exitCode: 1, timedOut: false)
    }
  }

  override func setUp() async throws {
    try await super.setUp()
    try XCTSkipIf(sh("command -v git", in: NSTemporaryDirectory()).exit != 0, "git is missing")
    let made = FileManager.default.temporaryDirectory
      .appendingPathComponent("followed-writes-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
    scratch = URL(fileURLWithPath: VCSStatusService.canonicalPath(made.path))
  }

  override func tearDown() async throws {
    // The router is the process's: leave no project registration of this test's behind.
    router.replaceLocal([])
    if let scratch { try? FileManager.default.removeItem(at: scratch) }
    try await super.tearDown()
  }

  // MARK: Scaffold

  func makeStatus(
    runner: any StatusCommandRunning = NoGitHubRunner()
  ) -> VCSStatusService {
    let status = VCSStatusService(projectStore: projects)
    status.statusResolver = WorkroomStatusResolver(runner: runner)
    status.followedProbeDebounce = 0
    status.makeRepositoryWatcher = { _ in NoWatcher() }
    // A registration retry waits for its test: never a real 2 s sleep, and never a hot loop.
    status.followedRegistrationRetryWait = { _ in try? await Task.sleep(for: .seconds(3600)) }
    return status
  }

  func makeStore(_ status: VCSStatusService) -> AppStore {
    let store = AppStore(
      projectStore: projects, vcsStatus: status, terminalsSection: section,
      commitHistory: HistoryModel(resolve: { _ in GitProvider() }))
    store.confirmOnCloseOverrideForTesting = false
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    store.terminals.recordUnrecognizedTool = { _ in }
    store.terminals.recency = SwitcherRecency()
    store.terminals.sessionService = PersistentSessionService(
      probe: { _ in .unhealthy(reason: "isolated") }, ownership: { _ in .notOwned },
      retag: { _, _ in true })
    store.inspectorVisibleOverrideForTesting = true
    store.isolatesInspectorSectionForTesting = true
    store.isolatesInspectorLayoutForTesting = true
    store.activeInspectorSection = .changes
    store.historySectionCollapsed = false
    return store
  }

  func openTerminal(_ store: AppStore) async throws -> TerminalTab {
    store.newTerminalInSelectedTarget()
    let target = try XCTUnwrap(store.selectedTarget)
    guard case .standalone = target.id else { throw XCTSkip("not a standalone terminal") }
    await store.followedFolderResolved()
    return try XCTUnwrap(store.terminals.tabs(for: target).first)
  }

  /// The shell in `tab` reports `folder`; wait for everything that follows it to settle.
  /// `toolbar: false` while a toolbar action is held on a gate: waiting for it would never end.
  func cd(
    _ store: AppStore, _ tab: TerminalTab, _ folder: String, toolbar: Bool = true
  ) async throws {
    try XCTUnwrap(store.terminals.surface(tab)).handlePwd(folder)
    await settle(store, toolbar: toolbar)
  }

  func settle(_ store: AppStore, toolbar: Bool = true) async {
    await store.followedFolderResolved()
    await store.vcsStatus.followedRegistrationsSettled()
    await store.vcsStatus.followedStatusSettled()
    await store.commitHistory.awaitCurrentLoad()
    if toolbar { await store.remoteState.awaitCurrentLoad() }
  }

  func changedPaths(_ store: AppStore) -> [String]? {
    store.vcsStatus.status(for: store.inspectorSubject)?.changedFiles?.map(\.path)
  }

  /// A commit of everything `target`'s status lists, through the store's commit ask.
  static func commit(
    _ store: AppStore, _ target: VCSActionTarget, message: String
  ) async -> VCSCommitResult {
    let files = store.vcsStatus.status(for: target)?.changedFiles ?? []
    return await withCheckedContinuation { done in
      store.performCommit(
        VCSCommitRequest(message: message, files: files, mode: .commit), on: target
      ) { done.resume(returning: $0) }
    }
  }

  func act(_ store: AppStore, _ action: VCSRemoteAction) async {
    store.performRemoteAction(action)
    await store.remoteState.awaitCurrentLoad()
  }

  // MARK: Repositories on disk

  @discardableResult
  func sh(_ cmd: String, in dir: String) -> (out: String, exit: Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", cmd]
    p.currentDirectoryURL = URL(fileURLWithPath: dir)
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    env["GIT_AUTHOR_NAME"] = "T"
    env["GIT_AUTHOR_EMAIL"] = "t@e.com"
    env["GIT_COMMITTER_NAME"] = "T"
    env["GIT_COMMITTER_EMAIL"] = "t@e.com"
    env["PATH"] = ShellEnvironment.path()
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return (out, p.terminationStatus)
  }

  func folder(_ name: String) -> String {
    let path = scratch.appendingPathComponent(name).path
    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
  }

  /// The app's own `git commit` reads the repository's config: an identity, and no signing.
  static let identity =
    "git config user.email t@e.com && git config user.name T && git config commit.gpgsign false"

  /// A git repository with one commit (`base`) and a pending edit to `a.txt`.
  func repo(_ name: String) -> String {
    let dir = folder(name)
    sh("git init -q -b main . && \(Self.identity)", in: dir)
    try? "x\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
    sh("git add -A && git commit -qm base", in: dir)
    try? "edited\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
    return dir
  }

  /// A clone of a local bare remote with `pushed` on `origin/main` and one commit (`local work`)
  /// not pushed yet. Returns the work tree and the bare remote.
  func clone(_ name: String) -> (work: String, bare: String) {
    let dir = folder(name)
    sh(
      """
      git init -q --bare -b main bare.git && git clone -q bare.git work && cd work \
        && \(Self.identity) && git checkout -q -b main \
        && echo one > a.txt && git add . && git commit -qm pushed && git push -qu origin main \
        && echo two > b.txt && git add . && git commit -qm 'local work'
      """, in: dir)
    return (dir + "/work", dir + "/bare.git")
  }

  func head(_ dir: String, _ ref: String = "HEAD") -> String {
    sh("git log -1 --format=%s \(ref)", in: dir).out
  }

  /// Wait for `path` to exist: a hook saying it has started.
  func waitForFile(_ path: String) async throws {
    for _ in 0..<400 where !FileManager.default.fileExists(atPath: path) {
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: path), "\(path) never appeared")
  }

  /// A hook in `repo` that says it started, then waits for its gate file.
  func installGatedHook(_ hook: String, in repo: String) -> (started: String, gate: String) {
    let started = repo + "/.git/hook-started"
    let gate = repo + "/.git/hook-gate"
    let script = """
      #!/bin/sh
      touch '\(started)'
      while [ ! -f '\(gate)' ]; do sleep 0.02; done
      exit 0

      """
    let path = repo + "/.git/hooks/\(hook)"
    try? FileManager.default.createDirectory(
      atPath: repo + "/.git/hooks", withIntermediateDirectories: true)
    try? script.write(toFile: path, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return (started, gate)
  }
}
