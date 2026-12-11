import AppKit
import CoreText

/// A caret's measures for a font and line height, as `TextSelectionManager` draws it, and how it
/// blinks: for a view that draws the engine's caret without a text view, such as a settings
/// preview, and for the engine's own caret, so the two can't drift apart.
public struct CaretMetrics: Equatable, Sendable {
  /// How long a blinking caret stays shown, and then hidden.
  public static let blinkInterval: TimeInterval = 0.5
  /// A bar's width, and an underline's or a hollow block's line.
  public static let lineWidth: CGFloat = 1
  /// An underline's thickness: thicker than a bar, or it reads as an underscore.
  public static let underlineThickness: CGFloat = 2

  /// The text's height in the font, as a row lays it out: the caret's, centred in its row.
  public let textHeight: CGFloat
  /// A row's height: the text's, times the line height.
  public let rowHeight: CGFloat
  /// A "0"'s width: a block's, underline's or hollow block's where it covers no character.
  public let characterWidth: CGFloat

  /// The caret's height: the text's, centred in its row, but never taller than the row. A line
  /// height under 1 clips the caret to its row, so it never covers the lines above and below.
  public var caretHeight: CGFloat { min(textHeight, rowHeight) }

  public init(font: NSFont, lineHeight: CGFloat = 1) {
    let zero = CTLineCreateWithAttributedString(
      NSAttributedString(string: "0", attributes: [.font: font]))
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    characterWidth = CGFloat(CTLineGetTypographicBounds(zero, &ascent, &descent, &leading))
    // As `Typesetter` measures a row's text.
    textHeight = ascent + descent + leading
    rowHeight = textHeight * lineHeight
  }
}
