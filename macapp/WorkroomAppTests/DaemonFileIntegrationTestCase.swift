import DaemonConnection
import DaemonConnectionTestSupport
import Synchronization
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The File service end to end: the shipped Rust daemon, the real Swift client, real repositories and
/// real filesystem changes. Mirrors `DaemonVCSIntegrationTests`, and is where the two halves of the
/// wire contract (`file.rs`/`watch.rs` and `DaemonFileProvider`/`DaemonClient`) are proven to agree.
///
/// The scaffold for `DaemonFileIntegrationTests`, `DaemonFileWatchTests` and
/// `DaemonHostWatcherTests`, which are split so they run on separate parallel workers.
class DaemonFileIntegrationTestCase: XCTestCase {
  var roots: [URL] = []
  var daemons: [DaemonHarness] = []
  var fakes: [FakeDaemon] = []
  var connections: [DaemonClient] = []

  override func tearDown() {
    for daemon in daemons { daemon.stop() }
    for fake in fakes { fake.stop() }
    for root in roots { try? FileManager.default.removeItem(at: root) }
    daemons = []
    fakes = []
    roots = []
    connections = []
    super.tearDown()
  }

  // MARK: Fixtures

  var environment: [String: String] {
    var env = ProcessInfo.processInfo.environment
    for key in [
      "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
      "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ] {
      env.removeValue(forKey: key)
    }
    env["PATH"] = ShellEnvironment.path()
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    return env
  }

  func root() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    roots.append(root)
    return root
  }

  @discardableResult
  func run(_ tool: String, _ args: [String], at root: URL) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [tool] + args
    process.environment = environment
    process.currentDirectoryURL = root
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
      XCTFail("\(tool) failed: \(text)")
      throw VCSError.io(text)
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func gitRepo() throws -> URL {
    let root = try root()
    try run("git", ["init", "-b", "main"], at: root)
    try run("git", ["config", "user.name", "Test"], at: root)
    try run("git", ["config", "user.email", "test@example.com"], at: root)
    return root
  }

  func connect() async throws -> (DaemonClient, DaemonHarness) {
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let connection = try await DaemonClient.connect(
      host: .local, socketPath: daemon.socketPath)
    connections.append(connection)
    return (connection, daemon)
  }

  func context(_ root: URL, shared: Bool = false) async throws -> FileContext {
    let location = try await RepositoryLocation.local(root.path)
    return FileContext(location: location, sharedLocation: shared ? location : nil)
  }

  func daemonFiles(_ root: URL, connection: DaemonClient) async throws
    -> FileProviding
  {
    try connection.files(context: try await context(root))
  }

  final class Deliveries: Sendable {
    private let items = Mutex<[(paths: [String], overflow: Bool)]>([])
    func add(_ paths: [String], _ overflow: Bool) {
      items.withLock { $0.append((paths, overflow)) }
    }
    var all: [(paths: [String], overflow: Bool)] { items.withLock { $0 } }
    func touched(_ name: String) -> Bool {
      all.contains { $0.paths.contains { $0.hasSuffix(name) } }
    }
    func wait(_ timeout: TimeInterval = 8, until condition: @Sendable () -> Bool) async -> Bool {
      let deadline = Date().addingTimeInterval(timeout)
      while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
      }
      return condition()
    }
  }
}
