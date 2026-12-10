//
//  LineFragment.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 6/29/23.
//

import AppKit
import TextEngineObjC

/// A ``LineFragment`` represents a subrange of characters in a line. Every text line contains at least one line
/// fragments, and any lines that need to be broken due to width constraints will contain more than one fragment.
public final class LineFragment: Identifiable, Equatable {
  public struct FragmentContent: Equatable {
    public enum Content: Equatable {
      case text(line: CTLine)
      case attachment(attachment: AnyTextAttachment)
    }

    public let data: Content
    public let width: CGFloat

    public var length: Int {
      switch data {
      case .text(let line):
        CTLineGetStringRange(line).length
      case .attachment(let attachment):
        attachment.range.length
      }
    }

    /// In release builds too, so the tests build for the release-only performance run.
    var isText: Bool {
      switch data {
      case .text:
        true
      case .attachment:
        false
      }
    }
  }

  public struct ContentPosition {
    let xPos: CGFloat
    let offset: Int
  }

  public let id = UUID()
  public var documentRange: NSRange = .notFound
  /// The line this fragment belongs to, and the fragment's range in offsets from that line's start.
  /// Set when the line is laid out; colour is looked up by these.
  public internal(set) weak var textLine: TextLine?
  public internal(set) var lineRange: NSRange = .notFound
  public var contents: [FragmentContent]
  /// A long line's rows (``LongLineRows``) are typeset only when they are looked at: until then a
  /// row has no contents, and an estimate stands for `estimatedRows` rows not yet broken.
  var isShaped = true
  var shapeGeneration = 0
  var estimatedRows = 0
  var isEstimate: Bool { estimatedRows > 0 }
  /// Whether this row of a long line only stands in, for a frame or two, between rows broken
  /// again after an edit and the rows the edit kept: no row starts where it does.
  var isBridge = false
  /// Whether this is a row broken from its start, as the rows around it were: neither an estimate
  /// nor a bridge.
  var isBroken: Bool { !isEstimate && !isBridge }
  public var width: CGFloat
  public var height: CGFloat
  public var descent: CGFloat
  public var scaledHeight: CGFloat

  /// The difference between the real text height and the scaled height
  public var heightDifference: CGFloat {
    scaledHeight - height
  }

  init(
    contents: [FragmentContent],
    width: CGFloat,
    height: CGFloat,
    descent: CGFloat,
    lineHeightMultiplier: CGFloat
  ) {
    self.contents = contents
    self.width = width
    self.height = height
    self.descent = descent
    self.scaledHeight = height * lineHeightMultiplier
  }

  public static func == (lhs: LineFragment, rhs: LineFragment) -> Bool {
    lhs.id == rhs.id
  }

  /// Finds the x position of the offset in the string the fragment represents.
  ///
  /// Underscored, because although this needs to be accessible outside this class, the relevant layout manager method
  /// should be used.
  ///
  /// - Parameter offset: The offset, relative to the start of the *line*.
  /// - Returns: The x position of the character in the drawn line, from the left.
  func _xPos(for offset: Int) -> CGFloat {
    guard let (content, position) = findContent(at: offset) else {
      return width
    }
    switch content.data {
    case .text(let ctLine):
      return CTLineGetOffsetForStringIndex(
        ctLine,
        CTLineGetStringRange(ctLine).location + offset - position.offset,
        nil
      ) + position.xPos
    case .attachment:
      return position.xPos
    }
  }

  package func findContent(at location: Int) -> (
    content: FragmentContent, position: ContentPosition
  )? {
    var position = ContentPosition(xPos: 0, offset: 0)

    for content in contents {
      let length = content.length
      let width = content.width

      if (position.offset..<(position.offset + length)).contains(location) {
        return (content, position)
      }

      position = ContentPosition(xPos: position.xPos + width, offset: position.offset + length)
    }

    return nil
  }

  package func findContent(atX xPos: CGFloat) -> (
    content: FragmentContent, position: ContentPosition
  )? {
    var position = ContentPosition(xPos: 0, offset: 0)

    for content in contents {
      let length = content.length
      let width = content.width

      if (position.xPos..<(position.xPos + width)).contains(xPos) {
        return (content, position)
      }

      position = ContentPosition(xPos: position.xPos + width, offset: position.offset + length)
    }

    return nil
  }
}
