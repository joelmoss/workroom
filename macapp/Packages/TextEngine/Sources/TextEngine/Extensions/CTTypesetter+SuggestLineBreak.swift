//
//  CTTypesetter+SuggestLineBreak.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 4/24/25.
//

import AppKit

extension CTTypesetter {
  /// Suggest a line break for the given line break strategy.
  /// - Parameters:
  ///   - typesetter: The typesetter to use.
  ///   - strategy: The strategy that determines a valid line break.
  ///   - startingOffset: Where to start breaking.
  ///   - constrainingWidth: The available space for the line.
  /// - Returns: An offset relative to the entire string indicating where to break.
  func suggestLineBreak(
    using string: NSAttributedString,
    strategy: LineBreakStrategy,
    subrange: NSRange,
    constrainingWidth: CGFloat
  ) -> Int {
    switch strategy {
    case .character:
      return suggestLineBreakForCharacter(
        string: string,
        startingOffset: subrange.location,
        constrainingWidth: constrainingWidth
      )
    case .word:
      return suggestLineBreakForWord(
        string: string,
        subrange: subrange,
        constrainingWidth: constrainingWidth
      )
    }
  }

  /// Suggest a line break for the character break strategy.
  /// - Parameters:
  ///   - typesetter: The typesetter to use.
  ///   - startingOffset: Where to start breaking.
  ///   - constrainingWidth: The available space for the line.
  /// - Returns: An offset relative to the entire string indicating where to break.
  private func suggestLineBreakForCharacter(
    string: NSAttributedString,
    startingOffset: Int,
    constrainingWidth: CGFloat
  ) -> Int {
    var breakIndex: Int
    // Check if we need to skip to an attachment

    breakIndex =
      startingOffset + CTTypesetterSuggestClusterBreak(self, startingOffset, constrainingWidth)
    guard breakIndex < string.length else {
      return breakIndex
    }
    let substring = string.attributedSubstring(from: NSRange(location: breakIndex - 1, length: 2))
      .string
    if substring == LineEnding.carriageReturnLineFeed.rawValue {
      // Breaking in the middle of the clrf line ending
      breakIndex += 1
    }

    return breakIndex
  }

  /// Suggest a line break for the word break strategy.
  /// - Parameters:
  ///   - typesetter: The typesetter to use.
  ///   - startingOffset: Where to start breaking.
  ///   - constrainingWidth: The available space for the line.
  /// - Returns: An offset relative to the entire string indicating where to break.
  private func suggestLineBreakForWord(
    string: NSAttributedString,
    subrange: NSRange,
    constrainingWidth: CGFloat
  ) -> Int {
    var breakIndex =
      subrange.location
      + CTTypesetterSuggestClusterBreak(self, subrange.location, constrainingWidth)
    let isBreakAtEndOfString = breakIndex >= subrange.max

    let isNextCharacterCarriageReturn = checkIfLineBreakOnCRLF(breakIndex, for: string)
    if isNextCharacterCarriageReturn {
      breakIndex += 1
    }

    let canLastCharacterBreak =
      (breakIndex - 1 > 0 && ensureCharacterCanBreakLine(at: breakIndex - 1, for: string))

    if isBreakAtEndOfString || canLastCharacterBreak {
      // Breaking either at the end of the string, or on a whitespace.
      return breakIndex
    } else if breakIndex - 1 > 0 {
      // Try to walk backwards until we hit a whitespace or punctuation
      var index = breakIndex - 1

      while breakIndex - index < 100 && index > subrange.location {
        if ensureCharacterCanBreakLine(at: index, for: string) {
          return index + 1
        }
        index -= 1
      }
    }

    return breakIndex
  }

  /// Ensures the character at the given index can break a line.
  /// - Parameter index: The index to check at.
  /// - Returns: True, if the character is a whitespace or punctuation character.
  private func ensureCharacterCanBreakLine(at index: Int, for string: NSAttributedString) -> Bool {
    // Scalar by scalar against shared sets: upstream made a `CharacterSet` of each character, and
    // a row of text with nowhere to break (base64, Japanese without spaces) steps back over 100
    // of them (#893).
    let text = string.string as NSString
    let subrange = text.rangeOfComposedCharacterSequence(at: index)
    if subrange.length == 1, let scalar = Unicode.Scalar(text.character(at: index)) {
      return Self.whitespace.contains(scalar) || Self.punctuation.contains(scalar)
    }
    let scalars = text.substring(with: subrange).unicodeScalars
    return scalars.allSatisfy { Self.whitespace.contains($0) }
      || scalars.allSatisfy { Self.punctuation.contains($0) }
  }

  private static let whitespace = CharacterSet.whitespacesAndNewlines
  private static let punctuation = CharacterSet.punctuationCharacters

  /// Check if the break index is on a CRLF (`\r\n`) character, indicating a valid break position.
  /// - Parameter breakIndex: The index to check in the string.
  /// - Returns: True, if the break index lies after the `\n` character in a `\r\n` sequence.
  private func checkIfLineBreakOnCRLF(_ breakIndex: Int, for string: NSAttributedString) -> Bool {
    guard breakIndex - 1 > 0 && breakIndex + 1 <= string.length else {
      return false
    }
    let substringRange = NSRange(location: breakIndex - 1, length: 2)
    let substring = string.attributedSubstring(from: substringRange).string

    return substring == LineEnding.carriageReturnLineFeed.rawValue
  }
}
