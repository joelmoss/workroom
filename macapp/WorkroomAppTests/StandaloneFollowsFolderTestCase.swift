import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// A standalone terminal's inspector follows its terminal's folder (#805, ADR 0081): the subject is
/// the folder the shell is in (OSC 7, else the folder it started in) and the innermost git
/// repository containing it, and History reads that repository. Real throwaway repositories on
/// disk; the folder arrives through the surface's pwd handler, as a shell's report does.
///
/// The scaffold for `StandaloneFollowsFolderTests`, `StandaloneFollowsFolderRepositoryTests` and
/// `StandaloneFollowsFolderLoaderTests`, which are split so they run on separate parallel workers.
@MainActor
class StandaloneFollowsFolderTestCase: XCTestCase {
  let projects = ProjectStore()
  let section = TerminalsSection()
  let workroom = SidebarID.workroom(project: "/p", name: "a")
  var scratch: URL!

  override func setUp() async throws {
    try await super.setUp()
    try XCTSkipIf(
      sh("command -v git", in: NSTemporaryDirectory()).exit != 0, "git is not installed")
    projects.projects = [
      Project(
        path: "/p", vcs: "git",
        workrooms: [Workroom(name: "a", path: "/p/a", vcsName: "workroom/a", warnings: [])])
    ]
    // Canonical (`/private/var/...`), as git names a repository's root: `realpath`, not
    // `resolvingSymlinksInPath`, which strips `/private` back off.
    let made = FileManager.default.temporaryDirectory
      .appendingPathComponent("follows-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
    let canonical = try XCTUnwrap(realpath(made.path, nil))
    defer { free(canonical) }
    scratch = URL(fileURLWithPath: String(cString: canonical))
  }

  override func tearDown() async throws {
    if let scratch { try? FileManager.default.removeItem(at: scratch) }
    try await super.tearDown()
  }

  // MARK: Store

  final class CountingProvider: LocalVCSProviding, Sendable {
    private let roots = Mutex<[String]>([])
    /// The roots History read a log of, in order.
    var logRoots: [String] { roots.withLock { $0 } }
    func log(root: URL, limit: Int) throws -> VCSHistoryPage {
      roots.withLock { $0.append(root.path) }
      return VCSHistoryPage(commits: [], reachedEnd: true)
    }
    func changeset(root: URL, commitID: String) async throws -> VCSChangeset {
      throw VCSError.io("x")
    }
    func fileDiff(root: URL, commitID: String, path: String) async throws -> String {
      throw VCSError.io("x")
    }
    func workingFileDiff(root: URL, path: String) async throws -> String { throw VCSError.io("x") }
    func fileContent(root: URL, rev: String, path: String) async throws -> String? { nil }
    func currentRef(root: URL) async throws -> VCSRef { .none }
  }

  let provider = CountingProvider()

  /// A window store with History showing, its log read through `provider`.
  /// `realHistory`: History reads through the repository router, as the app does, not `provider`.
  func makeStore(realHistory: Bool = false) -> AppStore {
    let store = AppStore(
      projectStore: projects, terminalsSection: section,
      commitHistory: realHistory
        ? HistoryModel() : HistoryModel(resolve: { [provider] _ in provider }))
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

  /// Open a standalone terminal in `store` and return its one terminal tab.
  func openTerminal(_ store: AppStore) async throws -> TerminalTab {
    store.newTerminalInSelectedTarget()
    let target = try XCTUnwrap(store.selectedTarget)
    guard case .standalone = target.id else { throw XCTSkip("not a standalone terminal") }
    await store.followedFolderResolved()
    return try XCTUnwrap(store.terminals.tabs(for: target).first)
  }

  /// The shell in `tab` reports `folder` (OSC 7); wait for its repository to resolve.
  func cd(_ store: AppStore, _ tab: TerminalTab, _ folder: String) async throws {
    try XCTUnwrap(store.terminals.surface(tab)).handlePwd(folder)
    await store.followedFolderResolved()
    await store.commitHistory.awaitCurrentLoad()
  }

  func followed(
    _ store: AppStore, file: StaticString = #filePath, line: UInt = #line
  ) -> FollowedFolder? {
    guard case .followed(let followed) = store.inspectorSubject else {
      XCTFail("subject is \(store.inspectorSubject)", file: file, line: line)
      return nil
    }
    return followed
  }

  /// One waiter let through per `open()`, whichever comes first.
  final class Gate: Sendable {
    private let state = Mutex<(permits: Int, waiters: [CheckedContinuation<Void, Never>])>((0, []))
    func pass() async {
      await withCheckedContinuation { continuation in
        let passes = state.withLock { s -> Bool in
          if s.permits > 0 {
            s.permits -= 1
            return true
          }
          s.waiters.append(continuation)
          return false
        }
        if passes { continuation.resume() }
      }
    }
    func open() {
      let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
        if s.waiters.isEmpty {
          s.permits += 1
          return nil
        }
        return s.waiters.removeFirst()
      }
      waiter?.resume()
    }
  }

  /// Real git with no per-call environment, as the daemon-routed runner has none.
  struct NoEnvironmentRunner: StatusCommandRunning {
    func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
      async -> CommandResult
    { await StatusCommandRunner().run(executable, args, in: directory, timeout: timeout) }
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
    p.standardError = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (String(data: data, encoding: .utf8) ?? "", p.terminationStatus)
  }

  /// A folder under the scratch directory, made.
  func folder(_ name: String) -> String {
    let path = scratch.appendingPathComponent(name).path
    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
  }

  /// A git repository with one commit on `branch`, and a `src/lib` folder inside it.
  func repo(_ name: String, branch: String = "main") -> String {
    let dir = folder(name)
    sh("git init -q -b \(branch) .", in: dir)
    try? FileManager.default.createDirectory(
      atPath: dir + "/src/lib", withIntermediateDirectories: true)
    try? "x\n".write(toFile: dir + "/src/lib/a.txt", atomically: true, encoding: .utf8)
    sh("git add -A && git commit -qm base", in: dir)
    return dir
  }
}
