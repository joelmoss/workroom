import AppKit
import XCTest

@testable import Workroom

/// Settings ▸ Editor (#895): the font file tabs draw in, which follows the terminal's until one is
/// chosen, and a tab's zoom on top of it. Menlo and Monaco ship with every Mac, so the fonts don't
/// depend on what this Mac has installed.
@MainActor
final class EditorTypographyTests: XCTestCase {
  private let terminal = TerminalTypography(family: "Menlo", size: 15)

  func testByDefaultItFollowsTheTerminalsFontAndSize() {
    let font = EditorTypography().font(zoom: 0, terminal: terminal)
    XCTAssertEqual(font.familyName, "Menlo")
    XCTAssertEqual(font.pointSize, 15)
  }

  func testAChosenFontAndSizeAreItsOwn() {
    let font = EditorTypography(family: "Monaco", size: 11).font(zoom: 0, terminal: terminal)
    XCTAssertEqual(font.familyName, "Monaco")
    XCTAssertEqual(font.pointSize, 11)
  }

  func testZoomAddsPointsWithinTheSizeRange() {
    let editor = EditorTypography(size: 12)
    XCTAssertEqual(editor.font(zoom: 3, terminal: terminal).pointSize, 15)
    XCTAssertEqual(editor.font(zoom: -100, terminal: terminal).pointSize, 6)
    XCTAssertEqual(editor.font(zoom: 100, terminal: terminal).pointSize, 72)
  }

  /// A family this Mac doesn't have draws in the system's monospaced font, not a proportional
  /// fallback.
  func testAMissingFamilyFallsBackToAMonospacedFont() {
    let font = EditorTypography(family: "No Such Font 895").font(zoom: 0, terminal: terminal)
    XCTAssertTrue(font.isFixedPitch, "fell back to \(font.fontName)")
    XCTAssertEqual(font.pointSize, 15)
  }

  /// Zoom steps a point at a time, and can't go past the size range: Zoom In does nothing once the
  /// font is as large as it gets.
  func testZoomStepsStopAtTheSizeRange() {
    let editor = EditorTypography(size: 70)
    XCTAssertEqual(editor.zoom(after: .zoomIn, from: 0, terminal: terminal), 1)
    XCTAssertEqual(editor.zoom(after: .zoomIn, from: 2, terminal: terminal), 2)
    XCTAssertEqual(editor.zoom(after: .zoomOut, from: 2, terminal: terminal), 1)
    XCTAssertEqual(editor.zoom(after: .actualSize, from: 2, terminal: terminal), 0)
    XCTAssertEqual(
      EditorTypography(size: 6).zoom(after: .zoomOut, from: 0, terminal: terminal), 0)
  }
}
