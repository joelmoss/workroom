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
