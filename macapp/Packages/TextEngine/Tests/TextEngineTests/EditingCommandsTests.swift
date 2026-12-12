import AppKit
import Testing

@testable import TextEngine

/// A file tab's editing commands (#900): Return keeps the line's indentation, Tab and Shift-Tab
/// indent and outdent, and Toggle Comment comments the selected lines in the language's syntax.
/// Each command is one undo step, and the selection stays on the same text.
@Suite("Editing commands")
@MainActor
struct EditingCommandsTests {
  private func harness(
    _ text: String, selection: NSRange, indentation: TextIndentation = .spaces(2),
    comment: CommentStyle? = CommentStyle(line: "//")
  ) -> EngineHarness {
    let harness = EngineHarness(text: text)
    harness.textView.indentation = indentation
    harness.textView.commentStyle = comment
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(selection)
    return harness
  }

  private func selected(_ textView: TextView) -> [NSRange] {
    textView.selectionManager.textSelections.map(\.range)
  }

  // MARK: Return

  @Test("Return keeps the line's indentation, and no more after a brace")
  func returnKeepsIndentation() {
    let harness = harness("  if x {", selection: NSRange(location: 8, length: 0))
    harness.textView.insertNewline(nil)
    #expect(harness.textView.string == "  if x {\n  ")
    #expect(selected(harness.textView) == [NSRange(location: 11, length: 0)])
  }

  @Test("Return on a blank indented line keeps its whitespace and indents the new one alike")
  func returnOnBlankLine() {
    let harness = harness("\t\t", selection: NSRange(location: 2, length: 0))
    harness.textView.insertNewline(nil)
    #expect(harness.textView.string == "\t\t\n\t\t")
  }

  @Test("Return inside the indentation takes only what is before the caret")
  func returnInsideIndentation() {
    let harness = harness("    x", selection: NSRange(location: 2, length: 0))
    harness.textView.insertNewline(nil)
    #expect(harness.textView.string == "  \n    x")
  }

  @Test("Return over several selections with different indents leaves a caret after each")
  func returnOverSeveralSelections() {
    let harness = harness("  ab\n    cd", selection: NSRange(location: 2, length: 1))
    harness.textView.selectionManager.setSelectedRanges([
      NSRange(location: 2, length: 1), NSRange(location: 9, length: 1),
    ])
    harness.textView.insertNewline(nil)
    #expect(harness.textView.string == "  \n  b\n    \n    d")
    #expect(
      selected(harness.textView) == [
        NSRange(location: 5, length: 0), NSRange(location: 16, length: 0),
      ])
    harness.textView.undo(nil)
    #expect(harness.textView.string == "  ab\n    cd")
  }

  // MARK: Tab

  @Test("Tab with no selection inserts spaces to the next indent stop")
  func tabToNextStop() {
    let harness = harness(
      "abc", selection: NSRange(location: 3, length: 0), indentation: .spaces(4))
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "abc ")
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "abc     ")
  }

  @Test("Tab counts a tab before the caret as tab width columns")
  func tabCountsTabs() {
    let harness = harness(
      "\tx", selection: NSRange(location: 2, length: 0),
      indentation: TextIndentation(usesTabs: false, width: 4, tabWidth: 4))
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "\tx   ")
  }

  @Test("Tab inserts one tab character when indenting with tabs")
  func tabWithTabs() {
    let harness = harness("ab", selection: NSRange(location: 1, length: 0), indentation: .tabs(4))
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "a\tb")
  }

  @Test("Tab with a selection inside one line replaces it, as typing would")
  func tabReplacesSelection() {
    let harness = harness("hello", selection: NSRange(location: 1, length: 3))
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "h o")
  }

  @Test("Tab with a selection over lines indents them, and the selection stays on them")
  func tabIndentsLines() {
    let text = "a\n\nb\nc"
    let harness = harness(text, selection: NSRange(location: 0, length: 4))
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "  a\n\n  b\nc", "the blank line stays bare")
    #expect(selected(harness.textView) == [NSRange(location: 0, length: 8)])
  }

  @Test("A whole line selected with its break is indented, not replaced")
  func tabIndentsWholeLine() {
    let harness = harness("a\nb", selection: NSRange(location: 0, length: 2))
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "  a\nb")
  }

  @Test("Indenting lines is one undo step")
  func indentUndo() {
    let harness = harness("a\nb", selection: NSRange(location: 3, length: 0))
    harness.textView.insertText("c")
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 4))
    harness.textView.insertTab(nil)
    #expect(harness.textView.string == "  a\n  bc")
    harness.textView.undo(nil)
    #expect(harness.textView.string == "a\nbc", "the typing before it stays")
  }

  // MARK: Shift-Tab

  @Test("Shift-Tab outdents the caret's line by one level")
  func backtabOutdentsCaretLine() {
    let harness = harness("      x", selection: NSRange(location: 7, length: 0))
    harness.textView.insertBacktab(nil)
    #expect(harness.textView.string == "    x")
    #expect(selected(harness.textView) == [NSRange(location: 5, length: 0)])
  }

  @Test("Shift-Tab outdents selected lines: one tab, or up to a level of spaces")
  func backtabOutdentsLines() {
    let harness = harness(
      "\t\ta\n b\nc", selection: NSRange(location: 0, length: 8),
      indentation: TextIndentation(usesTabs: true, width: 4, tabWidth: 4))
    harness.textView.insertBacktab(nil)
    #expect(harness.textView.string == "\ta\nb\nc")
  }

  @Test("Indent and Outdent act on the caret's line")
  func menuIndentOutdent() {
    let harness = harness("x", selection: NSRange(location: 1, length: 0))
    harness.textView.indentLines(nil)
    #expect(harness.textView.string == "  x")
    #expect(selected(harness.textView) == [NSRange(location: 3, length: 0)])
    harness.textView.outdentLines(nil)
    #expect(harness.textView.string == "x")
  }

  // MARK: Toggle Comment

  @Test("Toggle Comment comments non-blank lines at the least indentation, and back")
  func toggleLineComment() {
    let text = "  a\n\n    b\n"
    let harness = harness(text, selection: NSRange(location: 0, length: 10))
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "  // a\n\n  //   b\n")
    #expect(selected(harness.textView) == [NSRange(location: 0, length: 16)])
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == text)
  }

  @Test("Lines already commented get a second marker unless all of them are")
  func toggleMixedComments() {
    let harness = harness("// a\nb", selection: NSRange(location: 0, length: 6))
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "// // a\n// b")
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "// a\nb")
  }

  @Test("A marker with no space after it is still removed")
  func uncommentWithoutSpace() {
    let harness = harness(
      "  #x", selection: NSRange(location: 4, length: 0), comment: .init(line: "#"))
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "  x")
    #expect(selected(harness.textView) == [NSRange(location: 3, length: 0)])
  }

  @Test("A caret at the marker's place moves past it")
  func caretMovesPastMarker() {
    let harness = harness("x", selection: NSRange(location: 0, length: 0))
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "// x")
    #expect(selected(harness.textView) == [NSRange(location: 3, length: 0)])
  }

  @Test("A language with only block comments wraps the lines, and unwraps them")
  func toggleBlockComment() {
    let harness = harness(
      "  a {\n  }\n", selection: NSRange(location: 3, length: 4),
      comment: CommentStyle(block: ("/*", "*/")))
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "  /* a {\n  } */\n")
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "  a {\n  }\n")
  }

  @Test("A comment holding its start marker is unwrapped")
  func unwrapAroundAStartMarker() {
    let harness = harness(
      "/* see img/*.png */", selection: NSRange(location: 0, length: 0),
      comment: CommentStyle(block: ("/*", "*/")))
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "see img/*.png")
  }

  /// Block comments don't nest in CSS, HTML or Markdown: wrapping lines that already hold one
  /// would end the new comment at the inner one's end, leaving code live and a stray marker.
  @Test(
    "Lines already holding a block comment beep, not wrap or unwrap",
    arguments: ["a { color: red; /* note */ }", "/* a */ x /* b */"])
  func blockCommentAroundAnInnerCommentBeeps(text: String) {
    var beeps = 0
    let saved = TextView.beep
    TextView.beep = { beeps += 1 }
    defer { TextView.beep = saved }
    let harness = harness(
      text, selection: NSRange(location: 0, length: 0),
      comment: CommentStyle(block: ("/*", "*/")))
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == text)
    #expect(beeps == 1)
  }

  @Test("Toggle Comment beeps in a language with no comments")
  func noCommentSyntax() {
    var beeps = 0
    let saved = TextView.beep
    TextView.beep = { beeps += 1 }
    defer { TextView.beep = saved }
    let harness = harness("{}", selection: NSRange(location: 0, length: 0), comment: nil)
    harness.textView.toggleComment(nil)
    #expect(harness.textView.string == "{}")
    #expect(beeps == 1)
  }

  @Test("Toggle Comment is one undo step")
  func toggleUndo() {
    let harness = harness("a\nb", selection: NSRange(location: 0, length: 3))
    harness.textView.toggleComment(nil)
    harness.textView.undo(nil)
    #expect(harness.textView.string == "a\nb")
  }

  @Test("Read-only text beeps instead of commenting")
  func readOnlyRefuses() {
    var beeps = 0
    let saved = TextView.beep
    TextView.beep = { beeps += 1 }
    defer { TextView.beep = saved }
    let harness = harness("a", selection: NSRange(location: 0, length: 0))
    harness.textView.isEditable = false
    harness.textView.toggleComment(nil)
    harness.textView.indentLines(nil)
    #expect(harness.textView.string == "a")
    #expect(beeps == 2)
  }
}
