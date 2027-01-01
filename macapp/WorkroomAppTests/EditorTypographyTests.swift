import AppKit
import Defaults
import TextEngine
import XCTest

@testable import Workroom

/// Settings ▸ Editor (#895): the font file tabs draw in, its size and line height, the caret, and a
/// tab's zoom on top of the size. They are the editor's own: the terminal's settings change none of
/// them. Menlo and Monaco ship with every Mac, so the fonts don't depend on what this Mac has
/// installed.
@MainActor
final class EditorTypographyTests: XCTestCase {
  func testAChosenFontAndSizeAreItsOwn() {
    let font = EditorTypography(family: "Monaco", size: 11).font(zoom: 0)
    XCTAssertEqual(font.familyName, "Monaco")
    XCTAssertEqual(font.pointSize, 11)
  }

  func testZoomAddsPointsWithinTheSizeRange() {
    let editor = EditorTypography(size: 12)
    XCTAssertEqual(editor.font(zoom: 3).pointSize, 15)
    XCTAssertEqual(editor.font(zoom: -100).pointSize, 6)
    XCTAssertEqual(editor.font(zoom: 100).pointSize, 72)
  }

  /// What a new user sees: the font Workroom bundles, JetBrains Mono, at 13 points, a bar caret
  /// that blinks, and the font's own line height. And the same font each time it is asked for, so
  /// a file tab doesn't set its text's font again on every redraw.
  func testTheDefaults() {
    TerminalFontCatalog.registerBundledFonts()
    let defaults = EditorTypography.defaults
    let font = defaults.font(zoom: 0)
    XCTAssertEqual(font.familyName, TerminalFontCatalog.builtInFamily)
    XCTAssertEqual(font.pointSize, 13)
    XCTAssertEqual(font, defaults.font(zoom: 0))
    XCTAssertEqual(
      EditorTypography(family: "Menlo").font(zoom: 1),
      EditorTypography(family: "Menlo").font(zoom: 1))
    XCTAssertEqual(defaults.lineHeight, 1)
    XCTAssertEqual(defaults.caretShape, .bar)
    XCTAssertTrue(defaults.caretBlinks)
    XCTAssertTrue(defaults.softWrap)
  }

  /// The terminal's font, size and cursor are its own: changing them leaves the editor's as it is.
  func testTheTerminalsSettingsDontReachIt() {
    let keys: [Defaults._AnyKey] = [
      .terminalFontFamily, .terminalFontSize, .terminalLineHeight, .terminalCursorShape,
      .terminalCursorBlinks,
    ]
    defer { Defaults.reset(keys) }
    let before = EditorTypography.current
    Defaults[.terminalFontFamily] = "Menlo"
    Defaults[.terminalFontSize] = 20
    Defaults[.terminalLineHeight] = 1.5
    Defaults[.terminalCursorShape] = .underline
    Defaults[.terminalCursorBlinks] = false
    XCTAssertEqual(EditorTypography.current, before)
    XCTAssertEqual(EditorTypography.current.font(zoom: 0), before.font(zoom: 0))
  }

  /// A font chosen as "Same as Terminal" before the editor's settings were its own, saved as "",
  /// draws in the bundled font, not the terminal's.
  func testAnEmptyFamilyIsTheBundledFont() {
    TerminalFontCatalog.registerBundledFonts()
    XCTAssertEqual(EditorTypography(family: "").effectiveFamily, TerminalFontCatalog.builtInFamily)
    XCTAssertEqual(
      EditorTypography(family: "").font(zoom: 0).familyName, TerminalFontCatalog.builtInFamily)
  }

  /// Restore Defaults resets every one of the editor's settings: a setting added to the struct
  /// needs its key in `keys`.
  func testRestoreDefaultsCoversEverySetting() {
    let settings = Mirror(reflecting: EditorTypography.defaults).children.compactMap(\.label)
    let keys = Set(EditorTypography.keys.map(\.name))
    XCTAssertEqual(keys.count, settings.count, "settings \(settings), keys \(keys.sorted())")
  }

  /// Each caret shape is drawn as the engine's shape of the same name.
  func testCaretShapesAreTheEnginesShapes() {
    XCTAssertEqual(EditorCaretShape.allCases.map(\.caretShape), CaretShape.allCases)
    XCTAssertEqual(
      EditorCaretShape.allCases.map(\.label), ["Bar", "Block", "Underline", "Hollow Block"])
  }

  /// A family this Mac doesn't have draws in the system's monospaced font, not a proportional
  /// fallback.
  func testAMissingFamilyFallsBackToAMonospacedFont() {
    let font = EditorTypography(family: "No Such Font 895", size: 15).font(zoom: 0)
    XCTAssertTrue(font.isFixedPitch, "fell back to \(font.fontName)")
    XCTAssertEqual(font.pointSize, 15)
  }

  /// Zoom steps a point at a time, and can't go past the size range: Zoom In does nothing once the
  /// font is as large as it gets.
  func testZoomStepsStopAtTheSizeRange() {
    let editor = EditorTypography(size: 70)
    XCTAssertEqual(editor.zoom(after: .zoomIn, from: 0), 1)
    XCTAssertEqual(editor.zoom(after: .zoomIn, from: 2), 2)
    XCTAssertEqual(editor.zoom(after: .zoomOut, from: 2), 1)
    XCTAssertEqual(editor.zoom(after: .actualSize, from: 2), 0)
    XCTAssertEqual(EditorTypography(size: 6).zoom(after: .zoomOut, from: 0), 0)
  }

  /// A zoom from before the size was set higher can reach past the largest size, where the font
  /// stops: Zoom Out steps from the size shown, so the first press shows.
  func testZoomStepsFromTheSizeShown() {
    let editor = EditorTypography(size: 70)
    let largest = TerminalTypography.sizeRange.upperBound
    XCTAssertEqual(editor.zoom(after: .zoomOut, from: 5), largest - 1 - 70)
    XCTAssertEqual(editor.zoom(after: .zoomIn, from: 5), 5, "no larger")
  }
}
