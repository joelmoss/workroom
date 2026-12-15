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

  @Test("Undoing typing after joining the only two lines keeps the file's CRLF")
  func undoWithNoBreaksLeft() {
    let view = TextView(string: "a\r\nb")
    view.selectionManager.setSelectedRange(NSRange(location: 1, length: 2))
    view.deleteBackward(nil)
    view.insertText("x")
    view.undoManager?.undo()
    #expect(view.string == "ab")
    view.insertNewline(nil)
    #expect(view.string == "a\r\nb")
  }

  @Test("Undo and redo of typing don't take the line ending from pasted text")
  func undoAfterPastingDifferentBreaks() {
    let original = String(repeating: "a\r\n", count: 100)
    let pasted = String(repeating: "b\n", count: 15)
    let view = TextView(string: original)
    view.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    view.insertText(pasted)
    view.insertText("x")
    view.undoManager?.undo()
    #expect(view.string == pasted + original)
    #expect(view.lineEnding == .carriageReturnLineFeed)
    view.undoManager?.redo()
    #expect(view.string == pasted + "x" + original)
    #expect(returnAtEnd(of: view) == "\r\n")
  }

  @Test("A disk reload stays a separate undo step when a view joins and types")
  func undoAndRedoDetachedReload() {
    let manager = CEUndoManager()
    // The file changed from CR to CRLF while the view was detached.
    manager.registerBufferMutation(
      TextMutation(string: "\n", range: NSRange(location: 2, length: 0), limit: 3),
      replaced: "", isDiskReload: true)
    let view = TextView(string: "a\r\nb")
    view.shareUndoManager(manager)
    view.selectionManager.setSelectedRange(NSRange(location: 3, length: 0))

    // After an undo, typing next to the reload must still start a new group.
    view.insertText("x")
    manager.undo()
    view.insertText("y")
    manager.undo()
    #expect(view.string == "a\r\nb")
    manager.undo()
    #expect(view.string == "a\rb")
    #expect(view.lineEnding == .carriageReturn)
    manager.redo()
    #expect(returnAtEnd(of: view) == "\r\n")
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
