//
//  CursorView.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 8/15/23.
//

import AppKit
import TextEngineObjC

/// A caret's shape (`TextSelectionManager.caretShape`).
public enum CaretShape: String, CaseIterable, Sendable {
  /// A thin line before the character, as NSTextView's.
  case bar
  /// A filled box over the character, which is drawn in `TextSelectionManager.caretTextColor`.
  case block
  /// A line under the character.
  case underline
  /// An outlined box around the character.
  case hollowBlock
}

/// Draws a caret. Its blinking is in step with every other caret's (`CursorTimer`).
open class CursorView: NSView {
  /// The color of the cursor.
  public var color: NSColor {
    didSet { needsDisplay = true }
  }

  /// What the caret draws; its frame is the character's, but for a bar.
  var shape: CaretShape = .bar {
    didSet { if shape != oldValue { needsDisplay = true } }
  }

  /// The character a block covers, in the colour it is drawn in over the block; nil for none.
  var glyph: NSAttributedString? {
    didSet { if glyph != oldValue { needsDisplay = true } }
  }

  /// Where the glyph's baseline starts, from the caret's top left: where its row draws it, since
  /// the caret sits on whole points and the character needn't.
  var glyphOrigin: CGPoint = .zero {
    didSet { if glyphOrigin != oldValue { needsDisplay = true } }
  }

  open override var isFlipped: Bool {
    true
  }

  override open func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Create a cursor view.
  /// - Parameters:
  ///   - color: The color of the cursor.
  init(color: NSColor = NSColor.labelColor) {
    self.color = color
    super.init(frame: .zero)
    wantsLayer = true
  }

  /// A bar's width, and an underline's or a hollow block's line.
  static let lineWidth: CGFloat = 1
  /// An underline's thickness: thicker than a bar, or it reads as an underscore.
  static let underlineThickness: CGFloat = 2

  open override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.setFillColor(color.cgColor)
    switch shape {
    case .bar:
      context.fill(bounds)
    case .block:
      context.fill(bounds)
      if let glyph {
        context.saveGState()
        // As a row draws its text (`LineFragmentRenderer`), so the character doesn't change as
        // the block blinks over it.
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSubpixelPositioning(true)
        context.setShouldSubpixelPositionFonts(true)
        context.setAllowsFontSubpixelQuantization(true)
        context.setShouldSubpixelQuantizeFonts(true)
        ContextSetHiddenSmoothingStyle(context, 16)
        context.textMatrix = .init(scaleX: 1, y: -1)
        context.textPosition = glyphOrigin
        CTLineDraw(CTLineCreateWithAttributedString(glyph), context)
        context.restoreGState()
      }
    case .underline:
      context.fill(
        CGRect(
          x: 0, y: bounds.maxY - Self.underlineThickness, width: bounds.width,
          height: Self.underlineThickness))
    case .hollowBlock:
      context.setStrokeColor(color.cgColor)
      context.setLineWidth(Self.lineWidth)
      context.stroke(bounds.insetBy(dx: Self.lineWidth / 2, dy: Self.lineWidth / 2))
    }
  }

  func blinkTimer(_ shouldHideCursor: Bool) {
    self.isHidden = shouldHideCursor
  }

  public required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}
