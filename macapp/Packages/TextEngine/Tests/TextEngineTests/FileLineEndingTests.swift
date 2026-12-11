import AppKit
import Testing

@testable import TextEngine

/// Return types the file's own line ending (#896), and the engine never converts one: a file
/// saved from it keeps the line endings it was read with.
@Suite("A file's line ending")
@MainActor
struct FileLineEndingTests {
  private func returnAtEnd(of textView: TextView) -> String {
    let before = textView.string as NSString
    textView.selectionManager.setSelectedRange(NSRange(location: before.length, length: 0))
    textView.insertNewline(nil)
    return (textView.string as NSString).substring(from: before.length)
  }

  @Test(
    "Return types the text's main line ending, a line feed when it has none",
    arguments: [
      ("one\r\ntwo\r\nthree", "\r\n"),
      ("one\ntwo\nthree", "\n"),
      ("one\rtwo\rthree", "\r"),
      ("one", "\n"),
      ("", "\n"),
      // The most common one wins.
      ("a\r\nb\r\nc\nd", "\r\n"),
    ])
  func returnTypesTheFilesLineEnding(text: String, typed: String) {
    let textView = TextView(string: text)
    #expect(returnAtEnd(of: textView) == typed)
  }

  @Test("New text is read for its line ending")
  func setTextDetects() {
    let textView = TextView(string: "one\ntwo\n")
    textView.setText("one\r\ntwo\r\n")
    #expect(textView.lineEnding == .carriageReturnLineFeed)
    #expect(returnAtEnd(of: textView) == "\r\n")
  }

  @Test("The line ending can be set")
  func setLineEnding() {
    let textView = TextView(string: "one")
    textView.lineEnding = .carriageReturnLineFeed
    #expect(textView.layoutManager.detectedLineEnding == .carriageReturnLineFeed)
    #expect(returnAtEnd(of: textView) == "\r\n")
  }

  @Test("Mixed line endings are kept as they are")
  func mixedLineEndingsKept() {
    let mixed = "a\r\nb\nc\rd"
    let textView = TextView(string: "")
    textView.setText(mixed)
    #expect(textView.textStorage.string == mixed)
    #expect(TextView(string: mixed).textStorage.string == mixed)
  }
}
