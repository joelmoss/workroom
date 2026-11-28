import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The scaffold the followed-repository pull request tests share on top of
/// `FollowedRepositoryWritesTestCase`: a recording `gh` runner and the waits for its writes.
@MainActor
class FollowedRepositoryPullRequestWritesTestCase: FollowedRepositoryWritesTestCase {
  /// `git` runs for real. `gh repo view` names each repository after its folder (`octo/<name>`),
  /// so the `--repo` a pull request write carries says which repository it addressed; the writes
  /// (`gh pr ready`, `gh pr merge`, …) are recorded and answer `writeResult`, and with `gated` each
  /// waits for `release()` first. Every other `gh` call answers as a branch with no pull request.
  final class RecordingGitHubRunner: StatusCommandRunning, @unchecked Sendable {
    private let real = StatusCommandRunner()
    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var calls: [[String]] = []
    private var released = false
    var gated = false
    var writeResult = CommandResult(stdout: "", stderr: "", exitCode: 0, timedOut: false)

    var writes: [[String]] { lock.withLock { recorded } }
    var allCalls: [[String]] { lock.withLock { calls } }
    func release() { lock.withLock { released = true } }

    func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
      async -> CommandResult
    {
      guard executable == "gh" else {
        return await real.run(executable, args, in: directory, timeout: timeout)
      }
      lock.withLock { calls.append(args) }
      switch args.first {
      case "--version":
        return CommandResult(
          stdout: "gh version 2.60.0 (2024-10-01)\n", stderr: "", exitCode: 0, timedOut: false)
      case "auth": return CommandResult(stdout: "", stderr: "", exitCode: 0, timedOut: false)
      default: break
      }
      if args.prefix(2) == ["repo", "view"] {
        let name = (directory as NSString).lastPathComponent
        return CommandResult(
          stdout: "https://github.com/octo/\(name)\n", stderr: "", exitCode: 0, timedOut: false)
      }
      let writeVerbs: Set<String> = ["ready", "merge", "close", "reopen"]
      if args.first == "pr", args.count > 1, writeVerbs.contains(args[1]) {
        lock.withLock { recorded.append(args) }
        while gated, !lock.withLock({ released }) {
          try? await Task.sleep(for: .milliseconds(10))
        }
        return writeResult
      }
      // `gh pr list` and the rest: no pull request for the branch.
      return CommandResult(stdout: "[]", stderr: "", exitCode: 0, timedOut: false)
    }
  }

  static func pullRequest(
    _ number: Int, draft: Bool, mergeable: Bool = false
  ) -> PullRequestInfo {
    PullRequestInfo(
      number: number, title: "t", state: .open, isDraft: draft, url: "u", reviewDecision: nil,
      reviewers: [], mergeable: mergeable)
  }

  /// Seed what GitHub would have said about `target`'s pull request.
  static func seed(
    _ pr: PullRequestInfo, on target: VCSActionTarget, in s: VCSStatusService
  ) {
    switch target {
    case .row(let sid):
      var status = s.workroomStatuses[sid] ?? WorkroomStatus(dirty: false)
      status.pr = pr
      s.workroomStatuses[sid] = status
    case .followed(let root):
      var status = s.followedStatuses[root] ?? WorkroomStatus(dirty: false)
      status.pr = pr
      s.followedStatuses[root] = status
    }
  }

  func waitForPRAction(_ store: AppStore) async {
    for _ in 0..<400 where store.prActionInFlight {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(store.prActionInFlight, "the pull request action never settled")
  }

  func waitForWrites(_ runner: RecordingGitHubRunner, count: Int) async {
    for _ in 0..<400 where runner.writes.count < count {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(runner.writes.count, count, "gh writes: \(runner.writes)")
  }
}
