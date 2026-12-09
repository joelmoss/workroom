import WorkroomDomain
import XCTest

@testable import Workroom

/// The daemon restart's flow (`DaemonRestart`), with a fake CLI: what it asks, when it asks before
/// ending terminals, how long it shows, and what it does after each outcome. No daemon is involved.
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
    /// Each reattach's `sessionsEnded`, in order.
    var sessionsEnded: [Bool] = []
    var confirmations: [DaemonRestart.Confirmation] = []
    var reports: [(DaemonRestart.Origin, DaemonRestart.State)] = []
    /// What the progress presenter was told: "show menu", "hide".
    var progress: [String] = []
    /// What the progress showed, read as it was shown.
    var shownStates: [DaemonRestart.State] = []
  }

  nonisolated private static var wouldEnd: WorkroomCLIError {
    .sessionsWouldEnd(
      SessionsWouldEnd(reason: .repositoryBusy, detail: "git status", pid: 9),
      message: "The daemon can't keep its terminals.")
  }

  /// An agent, two shells and a run, all live; `exited` names the ones whose process has exited.
  private func panes(_ calls: Calls, exited: Set<String> = []) -> [DaemonRestartPane] {
    [
      ("agent", DaemonRestartPane.Kind.agent("Claude Code")), ("shell", .shell), ("shell2", .shell),
      ("run", .run),
    ].map { name, kind in
      DaemonRestartPane(kind: kind, hasExited: exited.contains(name)) { sessionsEnded in
        calls.reattached.append(name)
        calls.sessionsEnded.append(sessionsEnded)
      }
    }
  }

  private func progress(_ calls: Calls) -> DaemonRestart.Progress {
    DaemonRestart.Progress(
      show: { restart, origin in
        calls.progress.append("show \(origin)")
        calls.shownStates.append(restart.state)
      },
      hide: { calls.progress.append("hide") })
  }

  /// A restart whose CLI answers each call from `answers` in turn. `confirmsRestart` answers the
  /// first question, `confirmsEnding` the one before ending the terminals.
  private func restart(
    _ calls: Calls, confirmsRestart: Bool = true, confirmsEnding: Bool = true,
    exited: Set<String> = [], daemonAnswers: Bool = true, pacing: DaemonRestart.Pacing = .none,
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
        return confirmation.kind == .restart ? confirmsRestart : confirmsEnding
      },
      report: { origin, state in calls.reports.append((origin, state)) },
      progress: progress(calls),
      pacing: pacing)
  }

  nonisolated private static func report(_ outcome: DaemonRestartReport.Outcome)
    -> DaemonRestartReport
  {
    DaemonRestartReport(outcome: outcome, pid: 2, previousPID: 1)
  }

  // MARK: The first question

  func testEveryRestartAsksFirst() async {
    let calls = Calls()
    let flow = restart(calls, answers: [.success(Self.report(.keptSessions))])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.confirmations, [DaemonRestart.restartConfirmation])
    let question = DaemonRestart.restartConfirmation
    XCTAssertEqual(question.title, "Restart the daemon?")
    XCTAssertEqual(
      question.message,
      "Your terminals keep running. They pause for a moment while a new daemon takes them over.")
    XCTAssertEqual(question.confirmButton, "Restart Daemon")
    XCTAssertFalse(question.isDestructive)
    XCTAssertEqual(calls.runs, [false], "run once asked, keeping the terminals")
  }

  func testCancelAtTheFirstQuestionRunsNothing() async {
    let calls = Calls()
    let flow = restart(
      calls, confirmsRestart: false, answers: [.success(Self.report(.keptSessions))])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.confirmations.count, 1)
    XCTAssertEqual(calls.runs, [], "the CLI never ran")
    XCTAssertEqual(calls.refreshes, 0)
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(calls.progress, [], "no progress shown")
    XCTAssertTrue(calls.reports.isEmpty)
    XCTAssertEqual(flow.state, .idle)
  }

  func testWhileTheFirstQuestionIsUpTheStatusIsUnchanged() async {
    var release: CheckedContinuation<Bool, Never>?
    let flow = DaemonRestart(
      runner: { _ in Self.report(.keptSessions) }, panes: { [] }, refreshConnection: { true },
      confirm: { _ in await withCheckedContinuation { release = $0 } }, pacing: .none,
      status: { 7 })
    await flow.refreshStatus()
    let first = Task { await flow.restart(from: .settings) }
    while release == nil { await Task.yield() }
    XCTAssertEqual(flow.state, .confirming)
    XCTAssertEqual(flow.status, .running(7), "the daemon is as it was while the question is up")
    XCTAssertTrue(flow.isBusy)
    release?.resume(returning: false)
    await first.value
  }

  // MARK: Outcomes

  func testKeptSessionsRefreshesAndReattachesNothing() async {
    let calls = Calls()
    let flow = restart(calls, answers: [.success(Self.report(.keptSessions))])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.refreshes, 1, "the connection is made again")
    XCTAssertEqual(calls.reattached, [], "kept terminals stay attached; their relays re-attach")
    XCTAssertEqual(flow.state, .done("Daemon restarted. Terminals kept."))
    XCTAssertEqual(calls.reports.count, 1)
    XCTAssertEqual(calls.reports.first?.0, .menu)
    XCTAssertEqual(calls.progress, ["show menu"])
    XCTAssertEqual(calls.shownStates, [.restarting(.handingOver)])
  }

  /// A pane whose relay exited when its session went (a daemon killed by hand, say) comes back on
  /// a restart that kept the others; the live ones are left attached.
  func testKeptSessionsReopensOnlyThePanesWhoseProcessExited() async {
    let calls = Calls()
    let flow = restart(
      calls, exited: ["shell2", "run"], answers: [.success(Self.report(.keptSessions))])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.reattached, ["shell2"], "the run stays stopped")
    XCTAssertEqual(calls.sessionsEnded, [false], "kept: the pane keeps the generic notice")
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
    XCTAssertEqual(
      calls.sessionsEnded, [false, false], "started ended nothing: the generic notice")
    XCTAssertEqual(flow.state, .done("Daemon started. 1 agent resuming."))
  }

  func testStartedWithEveryPaneLiveReopensNothing() async {
    let calls = Calls()
    let flow = restart(calls, answers: [.success(Self.report(.started))])
    await flow.restart(from: .settings)
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(flow.state, .done("Daemon started."))
  }

  func testSessionsWouldEndAsksAgainThenRestartsWithEndSessions() async {
    let calls = Calls()
    let flow = restart(
      calls, answers: [.failure(Self.wouldEnd), .success(Self.report(.endedSessions))])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.runs, [false, true], "asked again with --end-sessions once confirmed")
    XCTAssertEqual(calls.confirmations.map(\.kind), [.restart, .endTerminals])
    let confirmation = calls.confirmations[1]
    XCTAssertEqual(confirmation.title, "Restart the daemon and end its terminals?")
    XCTAssertEqual(confirmation.confirmButton, "End Terminals and Restart")
    XCTAssertTrue(confirmation.isDestructive)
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
    XCTAssertEqual(
      calls.sessionsEnded, [true, true, true], "ended: each pane says the restart was why")
    XCTAssertEqual(flow.state, .done("Daemon restarted. 1 agent resuming."))
    XCTAssertEqual(
      calls.progress, ["show menu", "hide", "show menu"],
      "the progress makes way for the second question, then shows again")
    XCTAssertEqual(calls.shownStates, [.restarting(.handingOver), .restarting(.endingTerminals)])
  }

  func testEndedSessionsCountsTheShellsReopened() async {
    let calls = Calls()
    let flow = DaemonRestart(
      runner: { _ in Self.report(.endedSessions) },
      panes: {
        [
          DaemonRestartPane(kind: .shell) { _ in calls.reattached.append("shell") },
          DaemonRestartPane(kind: .shell) { _ in calls.reattached.append("shell") },
        ]
      },
      refreshConnection: { true }, confirm: { _ in true }, pacing: .none)
    await flow.restart(from: .menu)
    XCTAssertEqual(flow.state, .done("Daemon restarted. 2 terminals reopened."))
  }

  func testCancelAtTheSecondQuestionLeavesTheDaemonAlone() async {
    let calls = Calls()
    let flow = restart(calls, confirmsEnding: false, answers: [.failure(Self.wouldEnd)])
    await flow.restart(from: .menu)
    XCTAssertEqual(calls.runs, [false], "never asked with --end-sessions")
    XCTAssertEqual(calls.refreshes, 0)
    XCTAssertEqual(calls.reattached, [])
    XCTAssertEqual(flow.state, .idle)
    XCTAssertTrue(calls.reports.isEmpty, "nothing to report")
    XCTAssertEqual(calls.progress, ["show menu", "hide"])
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
    XCTAssertEqual(
      calls.sessionsEnded, [false, false],
      "whether this run ended them is unknown: the generic notice")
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

  // MARK: Busy, Done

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
      confirm: { confirmation in
        guard confirmation.kind == .endTerminals else { return true }
        return await withCheckedContinuation { release = $0 }
      }, pacing: .none)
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
    XCTAssertFalse(flow.isBusy, "a result waiting for Done never blocks another restart")
  }

  /// The result stays until Done puts it away; Done also takes the menu's alert down.
  func testTheResultStaysUntilDone() async {
    let calls = Calls()
    let flow = restart(calls, answers: [.success(Self.report(.keptSessions))])
    await flow.restart(from: .settings)
    XCTAssertTrue(flow.state.isFinished)
    flow.acknowledge()
    XCTAssertEqual(flow.state, .idle)
    while calls.progress.last != "hide" { await Task.yield() }
    flow.acknowledge()
    XCTAssertEqual(flow.state, .idle, "Done with nothing showing does nothing")
  }

  // MARK: Minimum display time

  /// A fake clock: `sleep` advances it, and waits on `release` when `holds` is set.
  @MainActor private final class FakeClock {
    var now = ContinuousClock.now
    var sleeps: [Duration] = []
    var holds = false
    var release: CheckedContinuation<Void, Never>?

    var pacing: DaemonRestart.Pacing {
      DaemonRestart.Pacing(
        minimum: .milliseconds(1500), now: { self.now },
        sleep: { duration in
          self.sleeps.append(duration)
          if self.holds { await withCheckedContinuation { self.release = $0 } }
          self.now += duration
        })
    }
  }

  /// The real work isn't slowed, the result is held back: a restart done in 0.4 s still shows as
  /// restarting until 1.5 s have passed since it began.
  func testAFastRestartHoldsItsResultUntilTheMinimumHasPassed() async {
    let clock = FakeClock()
    clock.holds = true
    let calls = Calls()
    let flow = DaemonRestart(
      runner: { _ in
        await MainActor.run { clock.now += .milliseconds(400) }
        return Self.report(.keptSessions)
      },
      panes: { [] },
      refreshConnection: {
        calls.refreshes += 1
        return true
      },
      confirm: { _ in true }, pacing: clock.pacing)
    let run = Task { await flow.restart(from: .settings) }
    while clock.release == nil { await Task.yield() }
    XCTAssertEqual(clock.sleeps, [.milliseconds(1100)], "only what is left of the 1.5 s")
    XCTAssertEqual(calls.refreshes, 1, "the work itself is already done")
    XCTAssertEqual(flow.state, .restarting(.handingOver), "still shows as restarting")
    XCTAssertTrue(flow.isBusy)
    clock.release?.resume()
    await run.value
    XCTAssertEqual(flow.state, .done("Daemon restarted. Terminals kept."))
  }

  func testASlowRestartIsNotHeldFurther() async {
    let clock = FakeClock()
    let flow = DaemonRestart(
      runner: { _ in
        await MainActor.run { clock.now += .seconds(2) }
        return Self.report(.keptSessions)
      },
      panes: { [] }, refreshConnection: { true }, confirm: { _ in true }, pacing: clock.pacing)
    await flow.restart(from: .settings)
    XCTAssertEqual(clock.sleeps, [], "past 1.5 s already: no wait")
    XCTAssertEqual(flow.state, .done("Daemon restarted. Terminals kept."))
  }

  /// A failure is held as a success is, and so is the refusal before the second question: the
  /// progress never flashes. The time counts again from when the user confirms ending terminals.
  func testAFailureAndTheSecondQuestionAreHeldToo() async {
    let clock = FakeClock()
    let flow = DaemonRestart(
      runner: { endSessions in
        await MainActor.run { clock.now += .milliseconds(endSessions ? 1000 : 100) }
        if !endSessions { throw Self.wouldEnd }
        throw WorkroomCLIError.cli(kind: "DaemonUnavailable", message: "Gone.")
      },
      panes: { [] }, refreshConnection: { false }, confirm: { _ in true }, pacing: clock.pacing)
    await flow.restart(from: .settings)
    XCTAssertEqual(clock.sleeps, [.milliseconds(1400), .milliseconds(500)])
    XCTAssertEqual(flow.state, .failed("Gone."))
  }

  // MARK: Order

  /// Panes attach again before the connection is made again: their attach needs only the new
  /// daemon, and the refresh may wait on each window's reload.
  func testPanesReattachBeforeTheConnectionRefresh() async {
    var order: [String] = []
    let flow = DaemonRestart(
      runner: { _ in Self.report(.endedSessions) },
      panes: { [DaemonRestartPane(kind: .shell) { _ in order.append("reattach") }] },
      refreshConnection: {
        order.append("refresh")
        return true
      },
      confirm: { _ in true }, pacing: .none)
    await flow.restart(from: .settings)
    XCTAssertEqual(order, ["reattach", "refresh"])
  }

  /// The panes attach again one at a time, letting the main actor run other work between them, so
  /// many panes don't hitch it. The step says so meanwhile.
  func testPanesReattachYieldingBetweenThem() async {
    var order: [String] = []
    var flow: DaemonRestart!
    flow = DaemonRestart(
      runner: { _ in Self.report(.endedSessions) },
      panes: {
        [
          DaemonRestartPane(kind: .shell) { _ in
            order.append("first")
            XCTAssertEqual(flow.state, .restarting(.reopening))
            Task { @MainActor in order.append("other work") }
          },
          DaemonRestartPane(kind: .shell) { _ in order.append("second") },
        ]
      },
      refreshConnection: { true }, confirm: { _ in true }, pacing: .none)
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

  func testEachStateSaysWhatItShows() {
    XCTAssertNil(DaemonRestart.State.idle.headline)
    XCTAssertNil(DaemonRestart.State.confirming.headline)
    XCTAssertEqual(
      DaemonRestart.State.restarting(.endingTerminals).headline?.title, "Restarting the daemon…")
    XCTAssertEqual(
      DaemonRestart.State.restarting(.endingTerminals).headline?.detail, "Ending terminals…")
    XCTAssertEqual(DaemonRestart.Step.handingOver.text, "Handing terminals over…")
    XCTAssertEqual(DaemonRestart.Step.reopening.text, "Reopening terminals…")
    XCTAssertEqual(
      DaemonRestart.State.done("Daemon restarted. Terminals kept.").headline?.detail,
      "Terminals kept.")
    XCTAssertEqual(
      DaemonRestart.State.failed("Gone.").headline?.title, "Couldn't restart the daemon")
  }

  func testTheStatusSaysWhetherTheDaemonRuns() async {
    let flow = DaemonRestart(
      runner: { _ in Self.report(.keptSessions) }, panes: { [] }, refreshConnection: { true },
      confirm: { _ in false }, pacing: .none, status: { nil })
    XCTAssertEqual(flow.status, .checking)
    XCTAssertEqual(flow.status.text, "Checking…")
    await flow.refreshStatus()
    XCTAssertEqual(flow.status, .notRunning)
    XCTAssertEqual(DaemonRestart.Status.running(42).text, "Running")
    XCTAssertEqual(DaemonRestart.Status.running(42).help, "The daemon is running as process 42.")
    XCTAssertEqual(DaemonRestart.Status.restarting.text, "Restarting…")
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
    let sentences: [(SessionsWouldEnd.Reason, String)] = [
      (.repositoryBusy, "A repository command is still running, or the daemon is stuck."),
      (.filesystemStuck, "A file lookup is stuck on a mount."),
      (.sessionsBusy, "A terminal is being ended or repainted."),
      (.handOffInProgress, "Another restart is already under way."),
      (.predatesHandOff, "The running daemon is too old to hand its terminals over."),
      (.unresponsive, "The daemon isn't answering."),
      (.failed, "The daemon can't hand its terminals over to a new one right now."),
      (.other("cosmic_rays"), "The daemon can't hand its terminals over to a new one right now."),
    ]
    for (reason, sentence) in sentences {
      XCTAssertEqual(DaemonRestart.reasonSentence(reason), sentence, reason.rawValue)
    }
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
