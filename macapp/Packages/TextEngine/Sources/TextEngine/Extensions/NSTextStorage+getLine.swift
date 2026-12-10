//
//  NSTextStorage+getLine.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 9/3/23.
//

import AppKit

extension NSString {
  func getNextLine(startingAt location: Int) -> NSRange? {
    let range = NSRange(location: location, length: 0)
    var end: Int = NSNotFound
    var contentsEnd: Int = NSNotFound
    self.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: range)
    if end != NSNotFound && contentsEnd != NSNotFound && end != contentsEnd {
      return NSRange(start: contentsEnd, end: end)
    } else {
      return nil
    }
  }
}

extension NSTextStorage {
  /// The text as an `NSString`, without the `String` bridge `string as NSString` makes. A release
  /// build removes that round trip, but a Debug build copies the whole text on each read, and the
  /// engine reads per line and per row drawn: a 1 MB file took 40 s to open (#895). Read it once
  /// and use it there and then: it is the storage's own text, which an edit changes.
  var text: NSString {
    (self as? LazyTextStorage)?.backingText ?? mutableString
  }

  func getNextLine(startingAt location: Int) -> NSRange? {
    text.getNextLine(startingAt: location)
  }
}
