import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The scaffold the followed-repository watch tests share on top of
/// `FollowedRepositoryStatusTestCase`: a linked-worktree helper and a canonicaliser that records
/// main-thread calls. A scaffold with no tests, so each watch class runs on its own parallel worker.
@MainActor
class FollowedRepositoryWatchTestCase: FollowedRepositoryStatusTestCase {
  /// A linked worktree of `root` at a sibling folder `name`, on a new branch `name`.
  func worktree(of root: String, _ name: String) -> String {
    let path = scratch.appendingPathComponent(name).path
    sh("git worktree add -q -b \(name) \(path)", in: root)
    return path
  }

  /// A canonicaliser that records any call made on the main thread, and stalls on `stalled` until
  /// released, as a hung network mount would.
  final class GuardedCanonicaliser: Sendable {
    let stalled: String?
    private let gate = DispatchSemaphore(value: 0)
    let onMainThread = Mutex<[String]>([])
    init(stalled: String? = nil) { self.stalled = stalled }
    var canonicalise: @Sendable (String) -> String {
      { [self] path in
        if Thread.isMainThread { onMainThread.withLock { $0.append(path) } }
        if path == stalled { _ = gate.wait(timeout: .now() + 5) }
        return VCSStatusService.canonicalPath(path)
      }
    }
    func release() { for _ in 0..<8 { gate.signal() } }
  }
}
