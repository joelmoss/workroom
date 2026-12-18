import DaemonConnection
import DaemonConnectionTestSupport
import Defaults
import UserNotifications
import WorkroomDomain
import XCTest

@testable import Workroom

/// Answering a coding agent's held request and replying in your own words (#770, #771): the
/// subscription's `answers` flag, the answerer's routing and error mapping, the Labs switch's
/// release, the notification's actions and the reply field's rules.
@MainActor
final class AgentAnsweringTests: XCTestCase {
  typealias F = AgentFixtures

  private let permission = ProgramStatusHeld(
    id: "held-1", program: "claude", tool: "Bash", summary: "git commit -m 'Fix'",
    alwaysLabel: "Always allow", alwaysScope: "Bash(git commit:*)",
    detail: ProgramStatusHeldDetail(text: "git commit -m 'Fix'\n# and push", truncated: true))

  private func until(
    _ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  // MARK: The subscription follows the Labs switch

  /// A host followed with the switch on subscribes saying it answers; turning the switch off
  /// tells it on the same connection, before watching stops.
  func testTheSubscriptionsAnswersFlagFollowsTheLab() async {
    let monitor = ProgramStatusMonitor()
    monitor.watchesHosts = true
    monitor.sleep = { _ in try await Task.sleep(for: .seconds(60)) }
    let connection = FakeProgramStatusConnection()
    monitor.connect = { _ in connection }
    monitor.setAnswers(true)
    monitor.watch(.local)
    await until(connection.answeringCalls.contains("subscribe answers=true"))
    connection.push(.snapshotComplete(boot: "b", sessions: []))
    await until(monitor.hosts[.local] == .live)

    monitor.setAnswers(false)
    await until(connection.answeringCalls.contains("resubscribe answers=false"))
    monitor.setAnswers(false)
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(
      connection.answeringCalls.filter { $0.hasPrefix("resubscribe") },
      ["resubscribe answers=false"],
      "an unchanged switch says nothing again")
  }

  /// The wiring: the directory, following the Labs switch, has every connected host subscribe
  /// saying it answers, and tells it when the switch goes off, before letting it go.
  func testTheDirectoryHasTheMonitorAnswerWhileTheLabIsOn() async {
    let suiteName = "AgentAnsweringTests.\(UUID().uuidString)"
    let suite = UserDefaults(suiteName: suiteName)!
    defer { suite.removePersistentDomain(forName: suiteName) }
    let lab = AgentsLab(key: Defaults.Key<Bool>("agentsLab", default: false, suite: suite))
    let monitor = ProgramStatusMonitor()
    monitor.watchesHosts = true
    monitor.sleep = { _ in try await Task.sleep(for: .seconds(60)) }
    monitor.connectedHosts = { AsyncStream { _ in } }
    let connection = FakeProgramStatusConnection()
    monitor.connect = { _ in connection }
    let directory = AgentsDirectory()
    directory.monitor = monitor
    directory.listSessions = { _ in [] }
    directory.start(lab: lab, alerts: ProgramStatusAlerts())

    lab.set(true)
    await until(connection.answeringCalls.contains("subscribe answers=true"))
    connection.push(.snapshotComplete(boot: "b", sessions: []))
    await until(monitor.hosts[.local] == .live)
    lab.set(false)
    await until(connection.answeringCalls.contains("resubscribe answers=false"))
    XCTAssertFalse(monitor.answers)
  }

  /// With the switch off a host subscribes as it did before answering existed.
  func testOffSubscribesWithoutAnswers() async {
    let monitor = ProgramStatusMonitor()
    monitor.watchesHosts = true
    monitor.sleep = { _ in try await Task.sleep(for: .seconds(60)) }
    let connection = FakeProgramStatusConnection()
    monitor.connect = { _ in connection }
    monitor.watch(.local)
    await until(connection.answeringCalls == ["subscribe answers=false"])
  }

  // MARK: The answerer

  func testAnAnswerGoesToTheSessionsHostWithItsHeldIDAndDecision() async {
    let connection = FakeProgramStatusConnection()
    let elsewhere = FakeProgramStatusConnection()
    let host = HostID.remote(UUID())
    var answerer = DaemonAgentAnswering()
    answerer.connection = { requested in requested == host ? connection : elsewhere }
    answerer.cannotAnswer = { _ in XCTFail("answered fine") }
    let session = F.session(host: host, held: permission)
    let always = F.row(session).answers.first { $0.decision == .always }!
    answerer.answer(always, for: session)
    await until(!connection.answeringCalls.isEmpty)
    XCTAssertEqual(connection.answeringCalls, ["answer \(session.id) held-1 always"])
    XCTAssertEqual(elsewhere.answeringCalls, [])
  }

  @MainActor
  private final class Hidden {
    var hosts: [HostID] = []
  }

  /// `stale` (another answer came first) says nothing: the status event clears the buttons.
  /// `unsupported` (a daemon from before answering) hides that host's buttons.
  func testAStaleAnswerIsQuietAndAnUnsupportedOneHidesTheHostsButtons() async {
    let connection = FakeProgramStatusConnection()
    let hidden = Hidden()
    var answerer = DaemonAgentAnswering()
    answerer.connection = { _ in connection }
    answerer.cannotAnswer = { hidden.hosts.append($0) }
    let session = F.session(held: permission)
    let allow = F.row(session).answers[0]

    connection.answerError.withLock { $0 = .stale }
    answerer.answer(allow, for: session)
    await until(connection.answeringCalls.count == 1)
    try? await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(hidden.hosts, [], "stale is no reason to hide anything")

    connection.answerError.withLock { $0 = .unsupported }
    answerer.answer(allow, for: session)
    await until(hidden.hosts == [.local])
  }

  /// A host that can't be answered offers no buttons on any surface, and a held request still
  /// shows, with Go to Terminal.
  func testAHostThatCantBeAnsweredOffersNoAnswers() {
    var session = F.session(held: permission)
    session.canAnswer = false
    let row = F.row(session)
    XCTAssertEqual(row.answers, [])
    XCTAssertEqual(row.group, .needsYou)
    XCTAssertNotNil(row.request)
    XCTAssertEqual(row.request?.isTerminalOnly, true)
  }

  /// The client against a daemon: `stale` and `unknown_session` come back typed, and an old
  /// daemon's refusal of the method is `unsupported`.
  func testTheClientMapsTheDaemonsRefusals() async throws {
    let fake = try FakeDaemon(
      version: 8,
      programStatusReplying: { request in
        if request.contains(#""held":"gone""#) { return #"{"version":1,"error":"stale"}"# }
        if request.contains(#""method":"release""#) && !request.contains(#""all":true"#) {
          return #"{"version":1,"error":"unknown_session"}"#
        }
        if request.contains(#""method":"answer""#) {
          return #"{"version":1,"error":"unsupported"}"#
        }
        return #"{"version":1,"result":{"ok":true}}"#
      })
    defer { fake.stop() }
    let client = try await DaemonClient.connect(host: .local, socketPath: fake.socketPath)
    let session = UUID()
    do {
      try await client.answer(session: session, held: "gone", decision: .allow)
      XCTFail("stale")
    } catch let error as ProgramStatusAnswerError {
      XCTAssertEqual(error, .stale)
    }
    do {
      try await client.answer(session: session, held: "x", decision: .option(1))
      XCTFail("unsupported")
    } catch let error as ProgramStatusAnswerError {
      XCTAssertEqual(error, .unsupported)
    }
    do {
      try await client.release(session: session)
      XCTFail("unknown session")
    } catch let error as ProgramStatusAnswerError {
      XCTAssertEqual(error, .unknownSession)
    }
    try await client.releaseAll()
    let sent = fake.receivedProgramStatusRequests
    XCTAssertTrue(sent.contains { $0.contains(#""decision":{"option":1}"#) }, "\(sent)")
    XCTAssertTrue(sent.contains { $0.contains(#""all":true"#) && !$0.contains("session") })
    await client.close()
  }

  // MARK: The Labs switch's release

  func testTurningTheLabOffReleasesEveryConnectedHost() async {
    let local = FakeProgramStatusConnection()
    let remote = FakeProgramStatusConnection()
    let host = HostID.remote(UUID())
    let saved = (
      AgentsLabTeardown.connectedHosts, AgentsLabTeardown.connection, AgentsLabTeardown.isEnabled
    )
    defer {
      (
        AgentsLabTeardown.connectedHosts, AgentsLabTeardown.connection,
        AgentsLabTeardown.isEnabled
      ) = saved
    }
    AgentsLabTeardown.connectedHosts = { [.local, host] }
    AgentsLabTeardown.connection = { $0 == .local ? local : remote }
    AgentsLabTeardown.isEnabled = true
    await AgentsLabTeardown.releaseEverywhere()
    XCTAssertEqual(local.answeringCalls, ["release all"])
    XCTAssertEqual(remote.answeringCalls, ["release all"])
  }

  /// In a test process the switch's release reaches no daemon.
  func testTheReleaseIsOffInATestProcess() {
    XCTAssertFalse(AgentsLabTeardown.isEnabled)
  }

  /// The request's and the buttons' words say what Always allow covers, and VoiceOver reads the
  /// request.
  func testTheRequestSaysWhatAlwaysCoversAndVoiceOverReadsIt() throws {
    let request = AgentRequest(permission, program: .agent(.claude))
    let always = try XCTUnwrap(request.answers.first { $0.decision == .always })
    XCTAssertEqual(always.accessibilityLabel, "Always Allow, covers Bash(git commit:*)")
    XCTAssertTrue(
      AgentAnswerButtons.help(always, programName: "Claude Code", key: "2")
        .contains("covers Bash(git commit:*)"))
    XCTAssertTrue(request.accessibilityLabel.contains("Wants to Bash: git commit -m 'Fix'"))
    XCTAssertTrue(request.accessibilityLabel.contains("cut short"))
  }

  func testOhMyPiShowsItsOwnApprovalDialogAndSessionScopeOnce() throws {
    let summary = "Allow tool: bash Command: npm test"
    let dialog = "Allow tool: bash\nCommand: npm test"
    let held = ProgramStatusHeld(
      id: "approval", program: "omp", tool: "bash", summary: summary,
      alwaysLabel: "Always allow", alwaysScope: "bash for this session",
      detail: ProgramStatusHeldDetail(text: dialog))
    let session = F.session(
      blocked: [F.record(.blocked, kind: .permission, message: "Approve?", app: "omp")],
      held: held)
    let row = F.row(session)
    XCTAssertEqual(row.rightNow?.text, summary)
    XCTAssertEqual(row.message, summary)
    XCTAssertEqual(row.request?.line, summary)
    guard case .needsYou(let request) = AgentCard(row: row, session: session).content else {
      return XCTFail("the card must show the approval")
    }
    XCTAssertEqual(request.line, summary)
    XCTAssertEqual(request.command, dialog)
    let always = try XCTUnwrap(request.answers.first { $0.decision == .always })
    XCTAssertEqual(
      AgentAnswerButtons.help(always, programName: row.program.name, key: "2"),
      "Answer “Always Allow” to Oh My Pi: covers bash for this session (2)")
    XCTAssertEqual(always.accessibilityLabel, "Always Allow, covers bash for this session")
  }

  /// A detail that only repeats the one-line summary has nothing more to show.
  func testADetailThatRepeatsTheSummaryIsLeftOut() {
    let same = ProgramStatusHeld(
      id: "h", tool: "Bash", summary: "ls", detail: ProgramStatusHeldDetail(text: "ls\n"))
    XCTAssertNil(AgentRequest(same, program: .agent(.claude)).detail)
  }

  // MARK: The notification's actions

  func testANotificationOffersAllowAndDenyOrAShortQuestionsOptions() {
    let session = UUID()
    let host = HostID.remote(UUID())
    func answer(_ held: ProgramStatusHeld?, labOn: Bool = true) -> NeedsYouAnswer? {
      NeedsYouActions.answer(for: held, session: session, host: host, labOn: labOn)
    }
    XCTAssertEqual(answer(permission)?.offer, .permission)
    XCTAssertNil(answer(permission, labOn: false), "Labs off: only Open")
    XCTAssertNil(answer(nil), "nothing held: only Open")
    func question(_ count: Int, answerable: Bool = true) -> ProgramStatusHeld {
      ProgramStatusHeld(
        id: "q", kind: .question,
        options: (0..<count).map { ProgramStatusHeldOption(label: "Option \($0)") },
        answerable: answerable)
    }
    XCTAssertEqual(answer(question(3))?.offer, .question(["Option 0", "Option 1", "Option 2"]))
    XCTAssertNil(answer(question(4)), "more than three options: only Open")
    XCTAssertNil(answer(question(2, answerable: false)), "only the terminal can answer it")

    let allowDeny = NeedsYouActions.permissionCategoryObject()
    XCTAssertEqual(
      allowDeny.actions.map(\.identifier),
      [NeedsYouActions.allowAction, NeedsYouActions.denyAction])
    XCTAssertEqual(allowDeny.actions.map(\.title), ["Allow", "Deny"])
    XCTAssertTrue(
      allowDeny.actions.allSatisfy { !$0.options.contains(.foreground) },
      "answering never brings the app forward")
    let short = answer(question(2))!
    XCTAssertEqual(
      NeedsYouActions.questionCategoryObject(short)?.actions.map(\.title), ["Option 0", "Option 1"])
    XCTAssertEqual(NeedsYouActions.categoryIdentifier(short), "agents.needsYou.question.q")
  }

  func testANotificationsActionAnswersTheRequestItShowed() {
    let session = UUID()
    let host = HostID.remote(UUID())
    let answer = NeedsYouAnswer(session: session, host: host, heldID: "held-1", offer: .permission)
    let info = NeedsYouActions.userInfo(answer)
    XCTAssertEqual(NeedsYouActions.decision(forAction: NeedsYouActions.allowAction), .allow)
    XCTAssertEqual(NeedsYouActions.decision(forAction: NeedsYouActions.denyAction), .deny)
    XCTAssertEqual(NeedsYouActions.decision(forAction: "agents.answer.option.2"), .option(2))
    XCTAssertNil(NeedsYouActions.decision(forAction: UNNotificationDefaultActionIdentifier))

    let spy = SpyAnswering()
    XCTAssertTrue(
      NeedsYouActions.respond(action: NeedsYouActions.denyAction, userInfo: info, answerer: spy))
    XCTAssertEqual(spy.sent.map(\.heldID), ["held-1"])
    XCTAssertEqual(spy.sent.map(\.decision), [.deny])
    XCTAssertFalse(
      NeedsYouActions.respond(
        action: UNNotificationDefaultActionIdentifier, userInfo: info, answerer: spy),
      "the banner's own click opens the terminal, as before")
  }

  /// The banner carries its actions' category and the request they answer; one with no answer
  /// is the plain banner it always was.
  func testTheBannersPayloadCarriesItsCategoryAndRequest() {
    let note = WorkroomNotification(
      id: UUID(), targetID: .workroom(project: "/p", name: "w"), tabID: UUID(), source: "p / w",
      title: "Terminal 1 in w needs you", body: nil, date: Date(), count: 1, episode: "b/s/r/1")
    XCTAssertNil(SystemNotifier.payload(for: note).categoryIdentifier)
    var answerable = note
    answerable.answer = NeedsYouAnswer(
      session: UUID(), host: .local, heldID: "held-1", offer: .permission)
    let payload = SystemNotifier.payload(for: answerable)
    XCTAssertEqual(payload.categoryIdentifier, NeedsYouActions.permissionCategory)
    XCTAssertEqual(payload.userInfo[NeedsYouActions.heldKey], "held-1")
    XCTAssertEqual(payload.userInfo[NeedsYouActions.hostKey], "local")
    XCTAssertNotNil(payload.userInfo["tabID"], "a click still opens its terminal")
  }

  /// Read as the banner posts: the request the episode's session holds then.
  func testTheBannersAnswerIsTheRequestHeldAsItPosts() {
    let monitor = ProgramStatusMonitor()
    let session = UUID()
    monitor.seed(
      session, records: [F.record(.blocked, kind: .permission)],
      detail: ProgramStatusDetail(held: permission))
    let episode = "fixture/\(session.uuidString.lowercased())//1"
    XCTAssertEqual(
      NeedsYouActions.answer(forEpisode: episode, monitor: monitor, labOn: true)?.heldID, "held-1")
    XCTAssertNil(NeedsYouActions.answer(forEpisode: episode, monitor: monitor, labOn: false))
    XCTAssertNil(
      NeedsYouActions.answer(
        forEpisode: episode, monitor: monitor, labOn: true, canAnswer: { _ in false }))
  }

  // MARK: Replying in your own words

  /// While a request is held the reply field is off: the answers are how to answer it.
  func testTheReplyFieldIsOffWhileARequestIsHeld() {
    XCTAssertNotNil(F.row(F.session(held: permission)).request)
    XCTAssertNil(F.row(F.session(working: true)).request)
    XCTAssertEqual(AgentReplyField.heldNote, "Answer the request first")
  }

  /// A digit typed in a reply never answers the selected row, and ↩ there never opens it.
  func testKeysTypedInAReplyAreNeverTheTabs() {
    let row = F.row(F.session(held: permission))
    for key in [AgentsKeyboard.Key.digit(1), .return, .text("a"), .up, .escape] {
      XCTAssertEqual(
        AgentsKeyboard.action(
          for: key, rows: [row], selected: row.id, filter: "", inFilter: false, replying: true),
        .pass, "\(key)")
    }
    XCTAssertEqual(
      AgentsKeyboard.action(
        for: .digit(1), rows: [row], selected: row.id, filter: "", inFilter: false),
      .answer(row.answers[0], row: row.id), "not replying, 1 still answers")
  }

  /// A reply's hold on the tab's keys ends once the list or the filter has them, or its row is
  /// no longer shown (replying to an idle agent moves it to Working), so ↑↓ and 1–3 never stay
  /// dead.
  func testAReplysHoldOnTheKeysEndsWhenItsRowGoesOrTheListTakesThem() {
    let id = UUID()
    let other = UUID()
    XCTAssertEqual(AgentsKeyboard.replying(id, tabHasFocus: false, shown: [other, id]), id)
    XCTAssertNil(AgentsKeyboard.replying(id, tabHasFocus: true, shown: [id]), "the list took them")
    XCTAssertNil(AgentsKeyboard.replying(id, tabHasFocus: false, shown: [other]), "its row went")
    XCTAssertNil(AgentsKeyboard.replying(nil, tabHasFocus: false, shown: [id]))
  }

  /// A reply is typed into the session followed by Return, on its host.
  func testAReplySendsTheTextThenReturnToTheSessionsHost() async {
    let connection = FakeProgramStatusConnection()
    var replier = DaemonAgentReplying()
    replier.connection = { _ in connection }
    let session = F.session(host: .remote(UUID()), working: true)
    let outcome = await replier.reply("use batches of 500", to: session)
    XCTAssertEqual(outcome, .sent)
    XCTAssertEqual(connection.answeringCalls, ["send \(session.id) use batches of 500 enter=true"])

    connection.sendOutcome.withLock { $0 = .refused(kind: "SessionEnded", message: "") }
    let ended = await replier.reply("again", to: session)
    XCTAssertEqual(ended, .failed("This terminal has ended."))
    XCTAssertEqual(
      DaemonAgentReplying.outcome(.unsupported),
      .failed("This terminal's host runs an older Workroom that can't take replies."))
  }

  /// A test process's answerer and replier reach no daemon.
  func testATestProcessAnswersAndRepliesNowhere() {
    XCTAssertTrue(AgentAnswerers.shared is NoAgentAnswering)
    XCTAssertTrue(AgentRepliers.shared is NoAgentReplying)
  }
}
