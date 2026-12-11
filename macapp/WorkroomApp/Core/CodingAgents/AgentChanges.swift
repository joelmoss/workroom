import Foundation
import WorkroomDomain
import WorkroomVCS

/// What an Agents row's meta column says of its workroom's work (#761): its uncommitted line counts
/// and its branch's pull request, read from the status every window already keeps
/// (`VCSStatusService`), never probed for the row. Nil parts are not shown.
struct AgentChanges: Equatable {
  struct PullRequest: Equatable {
    let number: Int
    let title: String
    let state: PullRequestInfo.State
    let isDraft: Bool
    /// Where Open PR goes.
    var url: String = ""
    /// Its checks' state: its own checks once read, as the Pull Request panel sums them, else the
    /// branch's; nil for none to show.
    var checks: CIState? = nil
  }

  /// The working tree's lines added and removed against its last commit; nil when not read, or
  /// when it has no line changes.
  var lines: (insertions: Int, deletions: Int)?
  var pullRequest: PullRequest?

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.lines?.insertions == rhs.lines?.insertions && lhs.lines?.deletions == rhs.lines?.deletions
      && lhs.pullRequest == rhs.pullRequest
  }

  var isEmpty: Bool { lines == nil && pullRequest == nil }

  /// From a workroom's status: its line counts while it has any, and its open, merged or closed
  /// pull request.
  init(_ status: WorkroomStatus?) {
    if let status, let added = status.insertions, let removed = status.deletions,
      added + removed > 0
    {
      lines = (added, removed)
    }
    pullRequest = status.flatMap { status in
      status.pr.map {
        PullRequest(
          number: $0.number, title: $0.title, state: $0.state, isDraft: $0.isDraft, url: $0.url,
          checks: Self.checks(status))
      }
    }
  }

  /// The PR's checks as `PRPresentation.isFailing` reads them: its own list once probed
  /// (`checksCheckedAt`), else the branch's CI.
  private static func checks(_ status: WorkroomStatus) -> CIState? {
    guard status.checksCheckedAt != nil else { return status.ci }
    return switch PRPresentation.checksSummary(status.checks ?? [])?.semantic {
    case .ciFail: .failing
    case .ciRunning: .running
    case .ciPass: .passing
    case .neutral: .neutral
    case .dirty, .conflict, .unknown, nil: nil
    }
  }

  /// The row of a session's workroom in the window's sidebar, whose status is the row's: on this
  /// Mac the target its tag encodes; on a remote host the workroom some window lists it under
  /// (`AppStore.agentsTarget`). Nil for a terminal in no workroom.
  @MainActor
  static func workroomRow(of session: AgentSession) -> SidebarID? {
    guard let key = session.workroom else { return nil }
    if session.host == .local {
      guard let target = TargetID(encoded: key) else { return nil }
      switch target {
      case .root, .workroom: return target.sidebarID
      default: return nil
      }
    }
    return WindowRegistry.shared.allStores.lazy.compactMap {
      $0.agentsTarget(forSessionWorkroom: key, on: session.host)?.id.sidebarID
    }.first
  }
}
