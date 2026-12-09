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

  /// An agent, two shells and a run, all live; `exited` names the ones whose process has exited.
  private func panes(_ calls: Calls, exited: Set<String> = []) -> [DaemonRestartPane] {
    [
      ("agent", DaemonRestartPane.Kind.agent("Claude Code")), ("shell", .shell), ("shell2", .shell),
      ("run", .run),
    ].map { name, kind in
      DaemonRestartPane(kind: kind, hasExited: exited.contains(name)) {
        calls.reattached.append(name)
      }
    }
  }

  /// A restart whose CLI answers each call from `answers` in turn.
  private func restart(
    _ calls: Calls, confirms: Bool = true, exited: Set<String> = [], daemonAnswers: Bool = true,
    answers: [Result<DaemonRestartReport, Error>]
  ) -> DaemonRestart {
    let answers = answers
    return DaemonRestart(
      runner: { endSessions in
        calls.ran(endSessions)
        let index = calls.runs.count - 1
        return try answers[min(index, answers.count - 1)].get()
      },
      panes: { self.panes(calls, exited: exited) },
      refreshConnection: {
        calls.refreshes += 1
        return daemonAnswers
      },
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

  /// A pane whose relay exited when its session went (a daemon killed by hand, say) comes back on
  /// a restart that kept the others; the live ones are left attached.
  func testKeptSessionsReopensOnlyThePanesWhoseProcessExited() async {
    let calls = Calls()
    let flow = restart(
      calls, exited: ["shell2", "run"], answers: [.success(Self.report(.keptSessions))])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.reattached, ["shell2"], "the run stays stopped")
    XCTAssertEqual(flow.state, .done("Daemon restarted. 1 terminal reopened."))
  }

  /// No daemon ran, so a pane whose relay found none has exited: it attaches again. A live one is
  /// a shell the relay fell back to, which attaching again would kill.
  func testStartedReopensOnlyThePanesWhoseProcessExited() async {
    let calls = Calls()
    let flow = restart(
      calls, exited: ["agent", "shell", "run"], answers: [.success(Self.report(.started))])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.runs, [false])
    XCTAssertEqual(calls.refreshes, 1)
    XCTAssertEqual(calls.reattached, ["agent", "shell"])
    XCTAssertEqual(flow.state, .done("Daemon started. 1 agent resuming."))
  }

  func testStartedWithEveryPaneLiveReopensNothing() async {
    let calls = Calls()
    let flow = restart(calls, answers: [.success(Self.report(.started))])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(flow.state, .done("Daemon started."))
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
    XCTAssertEqual(
      calls.reattached, ["agent", "shell", "shell2"],
      "every live pane, its relay may not have exited yet; the run counted but stays stopped")
    XCTAssertEqual(flow.state, .done("Daemon restarted. 1 agent resuming."))
  }

  func testEndedSessionsCountsTheShellsReopened() async {
    let calls = Calls()
    let flow = DaemonRestart(
      runner: { _ in Self.report(.endedSessions) },
      panes: {
        [
          DaemonRestartPane(kind: .shell) { calls.reattached.append("shell") },
          DaemonRestartPane(kind: .shell) { calls.reattached.append("shell") },
        ]
      },
      refreshConnection: { true }, confirm: { _ in true })
    await flow.restart(from: .menu)
    XCTAssertEqual(flow.state, .done("Daemon restarted. 2 terminals reopened."))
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
      calls, exited: ["shell"],
      answers: [
        .failure(WorkroomCLIError.cli(kind: "DaemonUnavailable", message: "Nothing answers."))
      ])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.refreshes, 0)
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(flow.state, .failed("Nothing answers."))
    XCTAssertEqual(calls.reports.first?.1, .failed("Nothing answers."))
  }

  /// The restart that ends terminals can fail too, after the question, with the old daemon gone
  /// or not: the connection is made again, and once a daemon answers the panes left closed reopen.
  func testAFailureAfterConfirmingReopensThePanesLeftClosedOnceADaemonAnswers() async {
    let calls = Calls()
    let flow = restart(
      calls, exited: ["shell", "shell2", "run"],
      answers: [
        .failure(Self.wouldEnd),
        .failure(WorkroomCLIError.cli(kind: "DaemonUnavailable", message: "Gone.")),
      ])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.runs, [false, true])
    XCTAssertEqual(calls.refreshes, 1)
    XCTAssertEqual(calls.reattached, ["shell", "shell2"], "the live agent and the run stay")
    XCTAssertEqual(flow.state, .failed("Gone. 2 terminals reopened."))
  }

  /// The CLI's messages start lower case and end without a full stop.
  func testACLIMessageReadsAsASentenceBeforeTheReopenedTerminals() async {
    let calls = Calls()
    let flow = restart(
      calls, exited: ["shell"],
      answers: [
        .failure(Self.wouldEnd),
        .failure(
          WorkroomCLIError.cli(kind: "DaemonUnreachable", message: "the new daemon did not answer")),
      ])
    await flow.restart(from: .settings)
    XCTAssertEqual(flow.state, .failed("The new daemon did not answer. 1 terminal reopened."))
  }

  func testAFailureAfterConfirmingWithNoDaemonAnsweringReopensNothing() async {
    let calls = Calls()
    let flow = restart(
      calls, exited: ["shell"], daemonAnswers: false,
      answers: [
        .failure(Self.wouldEnd),
        .failure(WorkroomCLIError.cli(kind: "DaemonUnavailable", message: "Gone.")),
      ])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.refreshes, 1, "the connection is still made again")
    XCTAssertEqual(calls.reattached, [], "with no daemon a pane would get a plain shell")
    XCTAssertEqual(flow.state, .failed("Gone."))
  }

  func testAFailureAfterConfirmingWithEveryPaneLiveSaysOnlyTheFailure() async {
    let calls = Calls()
    let flow = restart(
      calls,
      answers: [
        .failure(Self.wouldEnd),
        .failure(WorkroomCLIError.cli(kind: "DaemonUnavailable", message: "Gone.")),
      ])
    await flow.restart(from: .settings)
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
      panes: { [] }, refreshConnection: { true },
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
      refreshConnection: {
        order.append("refresh")
        return true
      },
      confirm: { _ in true })
    await flow.restart(from: .settings)
    XCTAssertEqual(order, ["reattach", "refresh"])
  }

  /// The panes attach again one at a time, letting the main actor run other work between them, so
  /// many panes don't hitch it.
  func testPanesReattachYieldingBetweenThem() async {
    var order: [String] = []
    let flow = DaemonRestart(
      runner: { _ in Self.report(.endedSessions) },
      panes: {
        [
          DaemonRestartPane(kind: .shell) {
            order.append("first")
            Task { @MainActor in order.append("other work") }
          },
          DaemonRestartPane(kind: .shell) { order.append("second") },
        ]
      },
      refreshConnection: { true }, confirm: { _ in true })
    await flow.restart(from: .settings)
    XCTAssertEqual(order, ["first", "other work", "second"])
  }

  // MARK: Which panes

  /// A pane the retired Swift helper holds is not this daemon's: neither counted nor attached
  /// again. One the daemon holds is.
  func testOnlyPanesTheDaemonHoldsAreTheRestarts() {
    func view(helperHoldsIt: Bool) -> GhosttySurfaceView {
      let view = GhosttySurfaceView(
        workingDirectory: NSTemporaryDirectory(), command: nil, spawnsSurface: false)
      let session = UUID()
      view.attachment.tabSessionID = { session }
      view.attachment.service = PersistentSessionService(
        probe: { _ in .ready(version: "test") },
        ownership: { _ in helperHoldsIt ? .owned : .notOwned })
      return view
    }
    XCTAssertNil(DaemonRestart.pane(for: view(helperHoldsIt: true)))
    let daemons = view(helperHoldsIt: false)
    daemons.processExitedOverrideForTesting = true
    let pane = DaemonRestart.pane(for: daemons)
    XCTAssertEqual(pane?.kind, .shell)
    XCTAssertEqual(pane?.hasExited, true)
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
      "Daemon restarted. 3 terminals reopened.")
    XCTAssertEqual(
      DaemonRestart.resultText(.keptSessions, plan: DaemonRestartPlan()),
      "Daemon restarted. Terminals kept.")
    XCTAssertEqual(
      DaemonRestart.resultText(.keptSessions, plan: DaemonRestartPlan(shells: 1)),
      "Daemon restarted. 1 terminal reopened.", "never \"Terminals kept.\" when one reopened")
    XCTAssertEqual(DaemonRestart.resultText(.started, plan: DaemonRestartPlan()), "Daemon started.")
  }
}
