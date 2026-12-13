import SwiftUI
import XCTest

@testable import DesignSystem

/// A selected inspector row wears the accent only while its list has the keyboard (#902).
final class InspectorRowHighlightTests: XCTestCase {
  func testASelectedRowWearsTheAccentOnlyWhileItsListHasTheKeyboard() {
    let tokens = ThemeTokens(preview: nil)
    let keyed = InspectorRowHighlight(selected: true, hasKeyboard: true, hovering: true)
    XCTAssertEqual(keyed, .selectedWithKeyboard)
    XCTAssertEqual(keyed.fill(tokens), tokens.accent)
    XCTAssertEqual(keyed.foreground(tokens), tokens.accentForeground)

    let soft = InspectorRowHighlight(selected: true, hasKeyboard: false, hovering: true)
    XCTAssertEqual(soft.fill(tokens), tokens.rowSelection)
    XCTAssertNil(soft.foreground(tokens))

    XCTAssertEqual(
      InspectorRowHighlight(selected: false, hasKeyboard: true, hovering: true).fill(tokens),
      tokens.rowHover)
    XCTAssertEqual(
      InspectorRowHighlight(selected: false, hasKeyboard: true, hovering: false), .none)
  }
}
