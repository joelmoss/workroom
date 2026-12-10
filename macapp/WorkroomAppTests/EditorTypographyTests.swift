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

  /// What a new user sees: the terminal's built-in font, the one Workroom bundles, not the
  /// system's monospaced font standing in for it. And the same font each time it is asked for, so
  /// a file tab doesn't set its text's font again on every redraw.
  func testTheDefaultIsTheTerminalsBuiltInFontAndStable() {
    TerminalFontCatalog.registerBundledFonts()
    let terminal = TerminalTypography()
    let font = EditorTypography.defaults.font(zoom: 0, terminal: terminal)
    XCTAssertEqual(font.familyName, TerminalFontCatalog.builtInFamily)
    XCTAssertEqual(Double(font.pointSize), terminal.size)
    XCTAssertEqual(font, EditorTypography.defaults.font(zoom: 0, terminal: terminal))
    XCTAssertEqual(
      EditorTypography(family: "Menlo").font(zoom: 1, terminal: terminal),
      EditorTypography(family: "Menlo").font(zoom: 1, terminal: terminal))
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

  /// A zoom from before the size was set higher can reach past the largest size, where the font
  /// stops: Zoom Out steps from the size shown, so the first press shows.
  func testZoomStepsFromTheSizeShown() {
    let editor = EditorTypography(size: 70)
    let largest = TerminalTypography.sizeRange.upperBound
    XCTAssertEqual(editor.zoom(after: .zoomOut, from: 5, terminal: terminal), largest - 1 - 70)
    XCTAssertEqual(editor.zoom(after: .zoomIn, from: 5, terminal: terminal), 5, "no larger")
  }
}
