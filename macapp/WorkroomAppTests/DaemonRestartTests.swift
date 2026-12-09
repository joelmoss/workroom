import WorkroomDomain
import XCTest

@testable import Workroom

/// The daemon restart's flow (`DaemonRestart`), with a fake CLI: what it asks, when it asks before
/// ending terminals, and what it does after each outcome. No daemon is involved.
@MainActor
final class DaemonRestartTests: XCTestCase {
  /// What the fakes saw.
  private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var _runs: [Bool] = []
    var runs: [Bool] { lock.withLock { _runs } }
    func ran(_ endSessions: Bool) { lock.withLock { _runs.append(endSessions) } }
    var refreshes = 0
    var reattached: [String] = []
    var confirmations: [DaemonRestart.Confirmation] = []
    var reports: [(DaemonRestart.Origin, DaemonRestart.State)] = []
  }

  nonisolated private static var wouldEnd: WorkroomCLIError {
    .sessionsWouldEnd(
      SessionsWouldEnd(reason: "repository_busy", detail: "git status", pid: 9),
      message: "The daemon can't keep its terminals.")
  }

  private func panes(_ calls: Calls) -> [DaemonRestartPane] {
    [
      DaemonRestartPane(kind: .agent("Claude Code")) { calls.reattached.append("agent") },
      DaemonRestartPane(kind: .shell) { calls.reattached.append("shell") },
      DaemonRestartPane(kind: .shell) { calls.reattached.append("shell") },
      DaemonRestartPane(kind: .run) { calls.reattached.append("run") },
    ]
  }

  /// A restart whose CLI answers each call from `answers` in turn.
  private func restart(
    _ calls: Calls, confirms: Bool = true,
    answers: [Result<DaemonRestartReport, Error>]
  ) -> DaemonRestart {
    let answers = answers
    return DaemonRestart(
      runner: { endSessions in
        calls.ran(endSessions)
        let index = calls.runs.count - 1
        return try answers[min(index, answers.count - 1)].get()
      },
      panes: { self.panes(calls) },
      refreshConnection: { calls.refreshes += 1 },
      confirm: { confirmation in
        calls.confirmations.append(confirmation)
        return confirms
      },
      report: { origin, state in calls.reports.append((origin, state)) })
  }

  nonisolated private static func report(_ outcome: DaemonRestartReport.Outcome)
    -> DaemonRestartReport
  {
    DaemonRestartReport(outcome: outcome, pid: 2, previousPID: 1)
  }

  func testKeptSessionsAsksNothingRefreshesAndReattachesNothing() async {
    let calls = Calls()
    let flow = restart(calls, answers: [.success(Self.report(.keptSessions))])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.runs, [false], "asked once, keeping the terminals")
    XCTAssertTrue(calls.confirmations.isEmpty, "keeping terminals loses nothing: no question")
    XCTAssertEqual(calls.refreshes, 1, "the connection is made again")
    XCTAssertEqual(calls.reattached, [], "kept terminals stay attached; their relays re-attach")
    XCTAssertEqual(flow.state, .done("Daemon restarted. Terminals kept."))
    XCTAssertEqual(calls.reports.count, 1)
    XCTAssertEqual(calls.reports.first?.0, .menu)
  }

  func testStartedReattachesEveryLocalPane() async {
    let calls = Calls()
    let flow = restart(calls, answers: [.success(Self.report(.started))])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.runs, [false])
    XCTAssertEqual(calls.refreshes, 1)
    XCTAssertEqual(calls.reattached, ["agent", "shell", "shell", "run"])
    XCTAssertEqual(flow.state, .done("Daemon started. 1 agent resuming."))
  }

  func testSessionsWouldEndAsksThenRestartsWithEndSessions() async {
    let calls = Calls()
    let flow = restart(
      calls, answers: [.failure(Self.wouldEnd), .success(Self.report(.endedSessions))])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.runs, [false, true], "asked again with --end-sessions once confirmed")
    XCTAssertEqual(calls.confirmations.count, 1)
    let confirmation = calls.confirmations[0]
    XCTAssertEqual(confirmation.title, "Restart the daemon and end its terminals?")
    XCTAssertEqual(
      confirmation.plan, DaemonRestartPlan(agents: ["Claude Code"], shells: 2, runs: 1))
    XCTAssertEqual(
      confirmation.message,
      "A repository command is still running, or the daemon is stuck.\n\n"
        + "Restarting ends every terminal on this Mac. Claude Code will resume where it was, "
        + "2 terminals will start new shells, and 1 run command will stop.")
    XCTAssertEqual(calls.refreshes, 1)
    XCTAssertEqual(calls.reattached, ["agent", "shell", "shell", "run"])
    XCTAssertEqual(flow.state, .done("Daemon restarted. 1 agent resuming."))
  }

  func testCancelLeavesTheDaemonAlone() async {
    let calls = Calls()
    let flow = restart(calls, confirms: false, answers: [.failure(Self.wouldEnd)])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.runs, [false], "never asked with --end-sessions")
    XCTAssertEqual(calls.refreshes, 0)
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(flow.state, .idle)
    XCTAssertTrue(calls.reports.isEmpty, "nothing to report")
  }

  func testAFailureSaysTheCLIsMessageAndTouchesNothing() async {
    let calls = Calls()
    let flow = restart(
      calls,
      answers: [
        .failure(WorkroomCLIError.cli(kind: "DaemonUnavailable", message: "Nothing answers."))
      ])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.refreshes, 0)
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(flow.state, .failed("Nothing answers."))
    XCTAssertEqual(calls.reports.first?.1, .failed("Nothing answers."))
  }

  /// The restart that ends terminals can fail too, after the question.
  func testAFailureAfterConfirmingReattachesNothing() async {
    let calls = Calls()
    let flow = restart(
      calls,
      answers: [
        .failure(Self.wouldEnd),
        .failure(WorkroomCLIError.cli(kind: "DaemonUnavailable", message: "Gone.")),
      ])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.runs, [false, true])
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(flow.state, .failed("Gone."))
  }

  /// One restart at a time: a second asked while the first waits on its question does nothing.
  func testASecondRestartWhileOneRunsDoesNothing() async {
    let calls = Calls()
    var release: CheckedContinuation<Bool, Never>?
    let flow = DaemonRestart(
      runner: { endSessions in
        calls.ran(endSessions)
        if !endSessions { throw Self.wouldEnd }
        return Self.report(.endedSessions)
      },
      panes: { [] }, refreshConnection: {},
      confirm: { _ in await withCheckedContinuation { release = $0 } })
    let first = Task { await flow.restart(from: .menu) }
    while release == nil { await Task.yield() }
    XCTAssertTrue(flow.isBusy)
    XCTAssertEqual(flow.state, .confirming)
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.runs, [false], "the second never ran")
    release?.resume(returning: true)
    await first.value
    XCTAssertEqual(calls.runs, [false, true])
    XCTAssertEqual(flow.state, .done("Daemon restarted."))
    XCTAssertFalse(flow.isBusy)
  }

  /// Panes attach again before the connection is made again: their attach needs only the new
  /// daemon, and the refresh may wait on each window's reload.
  func testPanesReattachBeforeTheConnectionRefresh() async {
    var order: [String] = []
    let flow = DaemonRestart(
      runner: { _ in Self.report(.endedSessions) },
      panes: { [DaemonRestartPane(kind: .shell) { order.append("reattach") }] },
      refreshConnection: { order.append("refresh") },
      confirm: { _ in true })
    await flow.restart(from: .settings)
    XCTAssertEqual(order, ["reattach", "refresh"])
  }

  // MARK: Words

  func testTheMenuAlertSplitsTheResultIntoTitleAndDetail() {
    XCTAssertEqual(
      DaemonRestart.splitResult("Daemon restarted. 1 agent resuming.").0, "Daemon restarted.")
    XCTAssertEqual(
      DaemonRestart.splitResult("Daemon restarted. 1 agent resuming.").1, "1 agent resuming.")
    XCTAssertEqual(DaemonRestart.splitResult("Daemon started.").0, "Daemon started.")
    XCTAssertEqual(DaemonRestart.splitResult("Daemon started.").1, "")
  }

  func testTheConfirmationNamesUpToThreeAgentsAndCountsTheRest() {
    XCTAssertEqual(
      DaemonRestart.planSentences(DaemonRestartPlan(agents: ["Claude Code", "Codex"])),
      "Restarting ends every terminal on this Mac. Claude Code and Codex will resume where they "
        + "were.")
    XCTAssertEqual(
      DaemonRestart.planSentences(
        DaemonRestartPlan(agents: ["Claude Code", "Codex", "Claude Code", "Codex"], shells: 1)),
      "Restarting ends every terminal on this Mac. 4 coding agents will resume where they were "
        + "and 1 terminal will start a new shell.")
    XCTAssertEqual(
      DaemonRestart.planSentences(DaemonRestartPlan(runs: 2)),
      "Restarting ends every terminal on this Mac. 2 run commands will stop.")
    XCTAssertEqual(
      DaemonRestart.planSentences(DaemonRestartPlan()),
      "Restarting ends every terminal on this Mac. None is open in Workroom now.")
  }

  func testEachReasonHasItsSentence() {
    XCTAssertEqual(
      DaemonRestart.reasonSentence("filesystem_stuck"), "A file lookup is stuck on a mount.")
    XCTAssertEqual(
      DaemonRestart.reasonSentence("predates_hand_off"),
      "The running daemon is too old to hand its terminals over.")
    XCTAssertEqual(DaemonRestart.reasonSentence("unresponsive"), "The daemon isn't answering.")
    XCTAssertEqual(
      DaemonRestart.reasonSentence("sessions_busy"),
      "The daemon can't hand its terminals over to a new one right now.")
  }

  func testTheResultSaysWhatBecameOfTheTerminals() {
    let plan = DaemonRestartPlan(agents: ["Claude Code", "Codex"], shells: 1)
    XCTAssertEqual(
      DaemonRestart.resultText(.endedSessions, plan: plan), "Daemon restarted. 2 agents resuming.")
    XCTAssertEqual(
      DaemonRestart.resultText(.endedSessions, plan: DaemonRestartPlan(shells: 3)),
      "Daemon restarted. Terminals started new shells.")
    XCTAssertEqual(
      DaemonRestart.resultText(.keptSessions, plan: plan), "Daemon restarted. Terminals kept.")
    XCTAssertEqual(DaemonRestart.resultText(.started, plan: DaemonRestartPlan()), "Daemon started.")
  }
}
