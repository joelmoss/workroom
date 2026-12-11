import AppKit
import XCTest

@testable import Workroom

/// Where the Agents view's agent card goes (#922 stories 12–16, #925): trailing of the sidebar,
/// its top level with the row, moved up to stay on screen, flipped to the sidebar's other side
/// with no room. Screen coordinates, as AppKit's: y grows upwards.
final class AgentCardPlacementTests: XCTestCase {
  typealias P = AgentCardPlacement

  /// A 1440 × 900 screen whose visible frame starts above a 25 pt Dock.
  private let visible = NSRect(x: 0, y: 25, width: 1440, height: 850)
  /// A sidebar from x 100 to 360.
  private let sidebar = P.Sidebar(minX: 100, maxX: 360)

  func testTheCardOpensTrailingOfTheSidebarWithItsTopLevelWithTheRow() {
    let frame = P.frame(
      size: CGSize(width: 380, height: 200), rowTop: 700, sidebar: sidebar, visible: visible)
    XCTAssertEqual(frame, NSRect(x: 360 + P.gap, y: 500, width: 380, height: 200))
  }

  func testItIsAllowedPastTheWindowsEdgeWhileOnScreen() {
    // A sidebar in a small window near the screen's right: the card goes past the window.
    let frame = P.frame(
      size: CGSize(width: 380, height: 200), rowTop: 700,
      sidebar: P.Sidebar(minX: 700, maxX: 960), visible: visible)
    XCTAssertEqual(frame.minX, 960 + P.gap)
  }

  func testNearTheBottomOfTheScreenItMovesUpToStayOnIt() {
    let frame = P.frame(
      size: CGSize(width: 380, height: 300), rowTop: 120, sidebar: sidebar, visible: visible)
    XCTAssertEqual(frame.minY, 25 + P.screenMargin)
    XCTAssertEqual(frame.height, 300)
  }

  func testARowAboveTheVisibleFrameKeepsTheCardUnderTheMenuBar() {
    let frame = P.frame(
      size: CGSize(width: 380, height: 300), rowTop: 890, sidebar: sidebar, visible: visible)
    XCTAssertEqual(frame.maxY, 875 - P.screenMargin)
  }

  func testWithNoRoomTrailingItFlipsToTheSidebarsLeadingSide() {
    let frame = P.frame(
      size: CGSize(width: 600, height: 200), rowTop: 700,
      sidebar: P.Sidebar(minX: 1000, maxX: 1260), visible: visible)
    XCTAssertEqual(frame.maxX, 1000 - P.gap)
  }

  func testWithNoRoomEitherSideItStaysOnScreenOverTheSidebar() {
    let narrow = NSRect(x: 0, y: 0, width: 800, height: 600)
    let frame = P.frame(
      size: CGSize(width: 600, height: 200), rowTop: 500,
      sidebar: P.Sidebar(minX: 150, maxX: 410), visible: narrow)
    XCTAssertEqual(frame.maxX, 800 - P.screenMargin)
    XCTAssertGreaterThanOrEqual(frame.minX, P.screenMargin)
  }

  func testACardTallerThanTheScreenIsCutToIt() {
    let short = NSRect(x: 0, y: 0, width: 1440, height: 500)
    let frame = P.frame(
      size: CGSize(width: 600, height: 900), rowTop: 400, sidebar: sidebar, visible: short)
    XCTAssertEqual(frame.minY, P.screenMargin)
    XCTAssertEqual(frame.height, 500 - P.screenMargin * 2)
  }

  func testTheFrameIsOnWholePoints() {
    let frame = P.frame(
      size: CGSize(width: 380, height: 200.4), rowTop: 700.6, sidebar: sidebar, visible: visible)
    XCTAssertEqual(frame, frame.integral)
  }
}
