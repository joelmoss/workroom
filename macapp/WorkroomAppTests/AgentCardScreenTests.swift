import XCTest

@testable import Workroom

/// What the agent card and the peek show of a coding agent's screen (#922 stories 24, 29, 36,
/// 43–46, 51–52; #925): the card's last lines for its status, the peek's screen-height, "Not live"
/// on a stale host's last capture, and nothing where there is nothing true to show.
final class AgentCardScreenTests: XCTestCase {
  typealias S = AgentCardScreen

  private let screen = "one\ntwo\nthree\nfour\nfive\nsix"

  func testACardShowsTheLastLinesForItsStatus() {
    XCTAssertEqual(
      S.part(screen: .text(screen), lastCapture: nil, isStale: false, tailLines: 4, isPeek: false),
      .lines(["three", "four", "five", "six"], notLive: false))
    XCTAssertEqual(
      S.part(screen: .text(screen), lastCapture: nil, isStale: false, tailLines: 2, isPeek: false),
      .lines(["five", "six"], notLive: false))
  }

  // MARK: Needs you: the lines before the request (story 24)

  /// Claude Code's permission dialog as it draws it (the UI-test fixture's `AgentsScreens`).
  private let claudePermission = """
    ⏺ The login test waits on the session cookie before the redirect lands.

    ⏺ Update(test/system/login_test.rb)
      ⎿  Updated test/system/login_test.rb with 3 additions and 1 removal

    ⏺ Now I'll run the suite to check it passes.

    ╭──────────────────────────────────────────────────────────────╮
    │ Bash command                                                 │
    │                                                              │
    │   npm test -- --watch=false                                  │
    │                                                              │
    │ Do you want to proceed?                                      │
    │ ❯ 1. Yes                                                     │
    │   2. Yes, and don't ask again for npm test commands          │
    │   3. No, and tell Claude what to do differently (esc)        │
    ╰──────────────────────────────────────────────────────────────╯
    """

  /// Value: protects=a Needs you card's two screen lines are the context above the request's
  /// dialog, not the dialog's footer (its last answer and its border); fails_when=the card shows
  /// the screen's last two lines; seam=AgentCardScreen.part(onScreen:)
  func testANeedsYouCardShowsTheTwoLinesAboveClaudeCodesDialog() {
    XCTAssertEqual(
      S.part(
        screen: .text(claudePermission), lastCapture: nil, isStale: false, tailLines: 2,
        isPeek: false, onScreen: ["npm test -- --watch=false"]),
      .lines(
        [
          "  ⎿  Updated test/system/login_test.rb with 3 additions and 1 removal",
          "⏺ Now I'll run the suite to check it passes.",
        ], notLive: false))
  }

  /// Claude Code's question, its text the anchor.
  func testANeedsYouCardShowsTheTwoLinesAboveClaudeCodesQuestion() {
    let screen = """
      ⏺ The region column is empty on 1.2M rows. Each lookup is one indexed read, so the
        cost is in the writes.

      ╭──────────────────────────────────────────────────────────────╮
      │ Should the backfill run in batches of 500 or 1000?           │
      │                                                              │
      │ ❯ 1. 500   Slower, lighter on the database                   │
      │   2. 1000  Twice as fast                                     │
      ╰──────────────────────────────────────────────────────────────╯
      """
    XCTAssertEqual(
      S.part(
        screen: .text(screen), lastCapture: nil, isStale: false, tailLines: 2, isPeek: false,
        onScreen: ["Should the backfill run in batches of 500 or 1000?"]),
      .lines(
        [
          "⏺ The region column is empty on 1.2M rows. Each lookup is one indexed read, so the",
          "  cost is in the writes.",
        ], notLive: false))
  }

  /// Codex's approval, drawn with no box (constructed from its TUI's layout, not recorded): the
  /// dialog starts at its question, the line ending "?" just above the command.
  func testANeedsYouCardShowsTheTwoLinesAboveCodexsApproval() {
    let screen = """
      • Ran git status
        └ On branch main

      • I'll run the tests now.

        Would you like to run the following command?

        $ npm test -- --watch=false

      › 1. Yes, proceed (y)
        2. Yes, and don't ask again for this command (p)
        3. No, and tell Codex what to do differently (esc)

        Press enter to confirm or esc to cancel
      """
    XCTAssertEqual(
      S.part(
        screen: .text(screen), lastCapture: nil, isStale: false, tailLines: 2, isPeek: false,
        onScreen: ["npm test -- --watch=false"]),
      .lines(["  └ On branch main", "• I'll run the tests now."], notLive: false))
  }

  /// A request not found on screen (scrolled, reworded): the lines above a dialog box at the
  /// screen's foot, else the screen's last lines.
  func testARequestNotFoundOnScreenFallsBackToTheLinesAboveTheDialog() {
    XCTAssertEqual(
      S.part(
        screen: .text(claudePermission), lastCapture: nil, isStale: false, tailLines: 2,
        isPeek: false, onScreen: ["something else"]),
      .lines(
        [
          "  ⎿  Updated test/system/login_test.rb with 3 additions and 1 removal",
          "⏺ Now I'll run the suite to check it passes.",
        ], notLive: false))
    XCTAssertEqual(
      S.part(
        screen: .text(screen), lastCapture: nil, isStale: false, tailLines: 2, isPeek: false,
        onScreen: ["something else"]),
      .lines(["five", "six"], notLive: false))
  }

  func testACardWhoseStatusShowsNoScreenShowsNone() {
    XCTAssertEqual(
      S.part(screen: .text(screen), lastCapture: nil, isStale: false, tailLines: 0, isPeek: false),
      .none)
  }

  func testThePeekShowsTheWholeScreenWhateverTheStatus() {
    XCTAssertEqual(
      S.part(screen: .text(screen), lastCapture: nil, isStale: false, tailLines: 0, isPeek: true),
      .lines(["one", "two", "three", "four", "five", "six"], notLive: false))
  }

  func testWhileTheFirstReadIsOutItSaysSo() {
    XCTAssertEqual(
      S.part(screen: .loading, lastCapture: nil, isStale: false, tailLines: 4, isPeek: false),
      .reading)
    XCTAssertEqual(
      S.part(screen: .loading, lastCapture: nil, isStale: false, tailLines: 0, isPeek: true),
      .reading)
  }

  func testAScreenThatCantBeReadIsLeftOutOfTheCardAndSaidInThePeek() {
    XCTAssertEqual(
      S.part(screen: .unavailable, lastCapture: nil, isStale: false, tailLines: 4, isPeek: false),
      .none)
    XCTAssertEqual(
      S.part(screen: .unavailable, lastCapture: nil, isStale: false, tailLines: 0, isPeek: true),
      .unavailable)
  }

  func testAStaleHostsLastCaptureIsShownNotLive() {
    XCTAssertEqual(
      S.part(
        screen: .unavailable, lastCapture: "a\nb\nc", isStale: true, tailLines: 2, isPeek: false),
      .lines(["b", "c"], notLive: true))
    // Its last read may still be on screen as the link drops.
    XCTAssertEqual(
      S.part(
        screen: .text("x\ny"), lastCapture: "x\ny", isStale: true, tailLines: 4, isPeek: false),
      .lines(["x", "y"], notLive: true))
  }

  // MARK: The row's Read Screen action (story 57)

  func testReadScreenSpeaksTheScreensLastLinesWithTextOnThem() {
    XCTAssertEqual(
      S.spoken(.read("a\n\nb\nc  \n   \nd\ne\n\n"), program: "Claude Code"),
      "Claude Code's screen: b. c. d. e")
  }

  func testReadScreenSaysWhyThereIsNothingToRead() {
    XCTAssertEqual(
      S.spoken(.read("\n  \n"), program: "Codex"), "Codex's screen is empty")
    XCTAssertEqual(
      S.spoken(.read(nil), program: "Codex"), "Codex's screen can't be read right now")
    XCTAssertEqual(
      S.spoken(.stale, program: "Codex"),
      "Codex's host isn't connected, so its screen can't be read")
    XCTAssertEqual(
      S.spoken(.ended, program: "Codex"), "Codex's terminal has ended, so there's no screen to read"
    )
  }

  func testAStaleHostWithNoCaptureShowsNoScreen() {
    XCTAssertEqual(
      S.part(screen: .unavailable, lastCapture: nil, isStale: true, tailLines: 4, isPeek: false),
      .none)
    XCTAssertEqual(
      S.part(screen: .loading, lastCapture: nil, isStale: true, tailLines: 0, isPeek: true),
      .unavailable)
  }
}
