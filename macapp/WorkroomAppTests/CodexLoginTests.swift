import Defaults
import Foundation
import WorkroomDomain
import XCTest

@testable import Workroom

/// Synthetic accounts in temporary folders only. No real login is read.
final class CodexLoginTests: XCTestCase {
  private static let accountA = "codex-managed:90dfe7a1-9019-4b07-aab0-4b2fa2810eaa"
  private static let accountB = "codex-managed:556bdf68-3c5f-43b2-941d-71ed2a5ee0ec"

  private var folder: URL!
  private var links: DashboardPaneLinks!
  private var sessions: CodexSessionLogins!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    links = Defaults[.dashboardPaneLinks]
    sessions = Defaults[.codexSessionLogins]
    Defaults[.dashboardPaneLinks] = DashboardPaneLinks()
    Defaults[.codexSessionLogins] = CodexSessionLogins()
  }

  override func tearDownWithError() throws {
    Defaults[.dashboardPaneLinks] = links
    Defaults[.codexSessionLogins] = sessions
    try FileManager.default.removeItem(at: folder)
  }

  private func auth(
    user: String, workspace: String = "team", signIn: String?, token: String = "secret-token"
  ) -> Data {
    let claims = #"{"https://api.openai.com/auth":{"chatgpt_user_id":"\#(user)"}}"#
    let payload = Data(claims.utf8).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    let owner = signIn.map { #","login_owner_id":"\#($0)""# } ?? ""
    return Data(
      """
      {"auth_mode":"chatgpt","last_refresh":"\(token)","tokens":{"id_token":"e30.\(payload).sig",
       "access_token":"\(token)","refresh_token":"\(token)","account_id":"\(workspace)"\(owner)}}
      """.utf8)
  }

  private func save(_ data: Data) throws {
    try data.write(to: folder.appendingPathComponent("auth.json"), options: .atomic)
  }

  func testLoginSurvivesARefreshButNotAnotherSignInOrAccount() throws {
    let first = try XCTUnwrap(CodexLogin(auth(user: "user-a", signIn: "1")))
    XCTAssertEqual(CodexLogin(auth(user: "user-a", signIn: "1", token: "refreshed")), first)
    let again = try XCTUnwrap(CodexLogin(auth(user: "user-a", signIn: "2")))
    XCTAssertEqual(again.account, first.account)
    XCTAssertNotEqual(again.signIn, first.signIn)
    // People in one workspace have separate allowances, and so do one person's workspaces.
    let colleague = try XCTUnwrap(CodexLogin(auth(user: "user-b", signIn: "1")))
    let personal = try XCTUnwrap(CodexLogin(auth(user: "user-a", workspace: "me", signIn: "1")))
    let key = try XCTUnwrap(CodexLogin(Data(#"{"OPENAI_API_KEY":"sk-secret"}"#.utf8)))
    XCTAssertEqual(
      Set([first, colleague, personal, key, .noFile].map(\.account)).count, 5)

    let saved = String(decoding: try JSONEncoder().encode([first, key]), as: UTF8.self)
    for secret in ["user-a", "team", "secret"] { XCTAssertFalse(saved.contains(secret)) }
  }

  func testOnlyAMissingFileMeansNoLogin() throws {
    XCTAssertEqual(CodexLogin.read(folder: folder.path), .noFile)
    for unreadable in ["", "{", #"{"auth_mode":"chatgpt","tokens":{}}"#] {
      try save(Data(unreadable.utf8))
      XCTAssertNil(CodexLogin.read(folder: folder.path), unreadable)
    }
    let file = folder.appendingPathComponent("auth.json")
    try FileManager.default.removeItem(at: file)
    XCTAssertEqual(mkfifo(file.path, 0o600), 0)
    XCTAssertNil(CodexLogin.read(folder: folder.path), "a pipe must not block the read")
  }

  private func footer() throws -> DashboardFooter {
    DashboardFooter(try snapshot())
  }

  private func snapshot() throws -> CodexBarDashboard {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-12-27T12:00:00Z","host":{},"providers":[
        {"id":"codex","name":"Codex","enabled":true,"accounts":[
          {"id":"\(Self.accountA)","active":true,
           "windows":[{"kind":"weekly","usedPercent":11}]},
          {"id":"\(Self.accountB)","active":false,
           "windows":[{"kind":"weekly","usedPercent":88}]}]}]}
      """
    return try CodexBarDashboard.decode(Data(json.utf8))
  }

  @MainActor private func makeMonitor(
    read: @escaping @MainActor (DashboardSource.Request) async -> CodexBarDashboard? = { _ in nil }
  ) -> CodingAgentUsageMonitor {
    CodingAgentUsageMonitor(
      startAutomatically: false, dashboardSource: .init(mode: .live, read: read),
      dashboardHome: folder, pollingEnabled: { true })
  }

  private func link(
    _ profile: DashboardProfile, to account: String, from pane: UUID? = nil
  ) throws {
    Defaults[.dashboardPaneLinks].link(
      profile, to: .init(provider: "codex", account: account), in: try footer(), from: pane)
  }

  private func shown(_ profile: DashboardProfile, _ run: CodexRun) throws -> Double? {
    Defaults[.dashboardPaneLinks].meter(for: profile, running: run, in: try footer())?
      .entry.windows.first?.percentage(at: .now)
  }

  /// Start Codex in a new pane of the linked folder, as a foreground confirmation does.
  @MainActor private func start(_ monitor: CodingAgentUsageMonitor, _ profile: DashboardProfile)
    async -> CodexRun
  {
    let run = CodexRun(pane: UUID(), login: await monitor.codexLogin(in: profile.directory))
    await monitor.checkDashboardDirectories(for: profile)
    return run
  }

  @MainActor
  func testSwitchingAccountsNeverShowsTheOtherLoginsUsage() async throws {
    let monitor = makeMonitor()
    let profile = try XCTUnwrap(DashboardProfile(local: .codex, directory: folder.path))
    try save(auth(user: "user-a", signIn: "1"))
    let unlinked = await monitor.codexLogin(in: folder.path)
    XCTAssertNil(unlinked, "a folder the user hasn't linked is never read")
    try link(profile, to: Self.accountA)
    await monitor.checkDashboardDirectories()
    let first = await start(monitor, profile)
    XCTAssertEqual(try shown(profile, first), 11)

    try save(auth(user: "user-a", signIn: "1", token: "refreshed"))
    await monitor.checkDashboardDirectories()
    XCTAssertEqual(try shown(profile, first), 11, "a token refresh is the same login")

    try save(auth(user: "user-b", signIn: "2"))
    let second = await start(monitor, profile)
    var saved = Defaults[.dashboardPaneLinks]
    XCTAssertEqual(saved.status(for: profile, in: try footer()), .loginChanged)
    XCTAssertNil(try shown(profile, first))
    XCTAssertNil(try shown(profile, second))
    XCTAssertFalse(saved.canLink(profile, running: first, in: try footer()))
    XCTAssertTrue(saved.canLink(profile, running: second, in: try footer()))
    // The pause survives a relaunch.
    saved = try JSONDecoder().decode(DashboardPaneLinks.self, from: JSONEncoder().encode(saved))
    XCTAssertEqual(saved.status(for: profile, in: try footer()), .loginChanged)

    try save(auth(user: "user-a", signIn: "3"))
    let third = await start(monitor, profile)
    XCTAssertEqual(try shown(profile, third), 11)
    XCTAssertNil(try shown(profile, second), "still running with the other account")
    XCTAssertNil(try shown(profile, first), "its sign-in was replaced")

    try save(auth(user: "user-b", signIn: "4"))
    let fourth = await start(monitor, profile)
    try link(profile, to: Self.accountB, from: fourth.pane)
    XCTAssertEqual(try shown(profile, fourth), 88)
    await monitor.checkDashboardDirectories()
    XCTAssertEqual(try shown(profile, fourth), 88)
    XCTAssertNil(try shown(profile, third), "relinking must not relabel an older session")
  }

  @MainActor
  func testOnlyThePaneThatMadeTheLinkVouchesForItsRunningCodex() async throws {
    let monitor = makeMonitor()
    let profile = try XCTUnwrap(DashboardProfile(local: .codex, directory: folder.path))
    try save(auth(user: "user-a", signIn: "1"))
    let here = CodexRun(pane: UUID(), login: nil)
    let elsewhere = CodexRun(pane: UUID(), login: nil)
    try link(profile, to: Self.accountA, from: here.pane)
    await monitor.checkDashboardDirectories()
    XCTAssertEqual(try shown(profile, here), 11)
    XCTAssertNil(try shown(profile, elsewhere))
    try save(auth(user: "user-a", signIn: "2"))
    await monitor.checkDashboardDirectories()
    XCTAssertNil(try shown(profile, here), "a new sign-in ends what the link vouched for")
  }

  @MainActor
  func testKeychainLoginKeepsItsLinkAndSigningOutPausesAKnownOne() async throws {
    let monitor = makeMonitor()
    let profile = try XCTUnwrap(DashboardProfile(local: .codex, directory: folder.path))
    try link(profile, to: Self.accountA)
    await monitor.checkDashboardDirectories()
    let keychain = await start(monitor, profile)
    XCTAssertEqual(keychain.login, .noFile)
    XCTAssertEqual(try shown(profile, keychain), 11)

    try save(auth(user: "user-a", signIn: "1"))
    let known = await start(monitor, profile)
    XCTAssertEqual(try shown(profile, known), 11)
    XCTAssertNil(try shown(profile, keychain))
    try save(Data("{".utf8))
    await monitor.checkDashboardDirectories()
    XCTAssertEqual(try shown(profile, known), 11, "an unreadable file proves nothing")
    try FileManager.default.removeItem(at: folder.appendingPathComponent("auth.json"))
    await monitor.checkDashboardDirectories()
    XCTAssertEqual(
      Defaults[.dashboardPaneLinks].status(for: profile, in: try footer()), .loginChanged)
  }

  @MainActor
  func testAFolderThatReplacedTheLinkedOneIsNotReadUntilItIsLinked() async throws {
    let monitor = makeMonitor()
    let work = folder.appendingPathComponent("work")
    let file = work.appendingPathComponent("auth.json")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
    try auth(user: "user-a", signIn: "1").write(to: file)
    let profile = try XCTUnwrap(DashboardProfile(local: .codex, directory: work.path))
    try link(profile, to: Self.accountA)
    await monitor.checkDashboardDirectories()
    let first = await start(monitor, profile)
    XCTAssertEqual(try shown(profile, first), 11)

    try FileManager.default.moveItem(at: work, to: folder.appendingPathComponent("moved"))
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
    try auth(user: "user-b", signIn: "2").write(to: file)
    let unread = await monitor.codexLogin(in: work.path)
    XCTAssertNil(unread, "even before the next folder check")
    await monitor.checkDashboardDirectories()
    let replaced = Defaults[.dashboardPaneLinks]
    XCTAssertTrue(replaced.directoryReplaced(profile))
    XCTAssertEqual(replaced.status(for: profile, in: try footer()), .conflict)
    Defaults[.dashboardPaneLinks].link(
      profile, to: .init(provider: "codex", account: Self.accountB), in: try footer(),
      moving: profile)
    XCTAssertNil(try shown(profile, first), "it ran in the folder that was here before")
    await monitor.checkDashboardDirectories()
    XCTAssertNil(try shown(profile, first))
    let second = await start(monitor, profile)
    XCTAssertEqual(try shown(profile, second), 88)
  }

  @MainActor
  func testEachReadingRechecksTheLoginWithoutANewCommand() async throws {
    let reading = try snapshot()
    let monitor = makeMonitor { _ in reading }
    let profile = try XCTUnwrap(DashboardProfile(local: .codex, directory: folder.path))
    try save(auth(user: "user-a", signIn: "1"))
    try link(profile, to: Self.accountA)
    await monitor.checkDashboardDirectories()
    let run = await start(monitor, profile)
    XCTAssertEqual(try shown(profile, run), 11)
    try save(auth(user: "user-b", signIn: "2"))
    let window = UUID()
    monitor.setDashboardWindow(window, visible: true)
    defer { monitor.setDashboardWindow(window, visible: false) }
    for _ in 0..<500 {
      if try shown(profile, run) == nil { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(try shown(profile, run))
  }

  func testSavedSessionLoginsKeepTheNewestAndReplaceTheirOwn() throws {
    let a = try XCTUnwrap(CodexLogin(auth(user: "user-a", signIn: "1")))
    let b = try XCTUnwrap(CodexLogin(auth(user: "user-b", signIn: "2")))
    var saved = CodexSessionLogins()
    let oldest = UUID()
    let kept = UUID()
    saved[oldest] = a
    saved[kept] = a
    for _ in 0..<198 { saved[UUID()] = a }
    saved[kept] = b
    XCTAssertEqual(saved[oldest], a)
    saved[UUID()] = a
    XCTAssertNil(saved[oldest])
    saved = try JSONDecoder().decode(CodexSessionLogins.self, from: JSONEncoder().encode(saved))
    XCTAssertEqual(saved[kept], b)
    saved[kept] = nil
    XCTAssertNil(saved[kept])
  }
}
