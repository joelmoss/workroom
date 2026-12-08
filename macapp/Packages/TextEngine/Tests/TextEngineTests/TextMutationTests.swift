import AppKit
import Testing

@testable import TextEngine

/// The helpers that replaced upstream's TextStory and Rearrange dependencies.
@Suite("Text mutation helpers")
struct TextMutationTests {
  @Test("Undo and redo restore the text through replacements, deletions and non-ASCII text")
  func undoRedoRoundTrip() {
    let textView = TextView(string: "let a = 1\nlet b = 2\n")
    let steps: [(NSRange, String)] = [
      (NSRange(location: 4, length: 1), "alpha"),  // replace
      (NSRange(location: 0, length: 4), ""),  // delete
      (NSRange(location: 6, length: 0), " // 日本語 🚀"),  // insert with a surrogate pair
      (NSRange(location: 0, length: 0), "\n\n"),  // insert newlines
    ]
    var states = [textView.string]
    for (range, string) in steps {
      textView.undoManager?.beginUndoGrouping()
      textView.replaceCharacters(in: range, with: string)
      textView.undoManager?.endUndoGrouping()
      states.append(textView.string)
    }
    for state in states.reversed().dropFirst() {
      textView.undo(nil)
      #expect(textView.string == state)
    }
    for state in states.dropFirst() {
      textView.redo(nil)
      #expect(textView.string == state)
    }
  }

  @Test("The inverse of a mutation puts back what it replaced")
  func inverseMutation() {
    let storage = NSTextStorage(string: "héllo 🚀 world")
    let mutation = TextMutation(
      string: "there", range: NSRange(location: 6, length: 2), limit: storage.length)
    let inverse = storage.inverseMutation(for: mutation)
    #expect(inverse.string == "🚀")
    #expect(inverse.range == NSRange(location: 6, length: 5))
    #expect(inverse.limit == storage.length - 2 + 5)
    storage.replaceCharacters(in: mutation.range, with: mutation.string)
    storage.replaceCharacters(in: inverse.range, with: inverse.string)
    #expect(storage.string == "héllo 🚀 world")
  }

  @Test("Selecting a word finds its edges")
  func selectWord() {
    let textView = TextView(string: "foo bar_baz(qux)")
    #expect(textView.findWordBoundary(at: 6) == NSRange(location: 4, length: 7))
    #expect(textView.findWordBoundary(at: 0) == NSRange(location: 0, length: 3))
    #expect(textView.findWordBoundary(at: 13) == NSRange(location: 12, length: 3))
  }

  @Test("A word ends at an emoji, on either side")
  func selectWordBesideEmoji() {
    // 😀 is two UTF-16 units, 3 and 4.
    let textView = TextView(string: "foo😀bar baz")
    #expect(textView.findWordBoundary(at: 6) == NSRange(location: 5, length: 3))
    #expect(textView.findWordBoundary(at: 1) == NSRange(location: 0, length: 3))
  }

  @Test("The last word of the text can be selected")
  func selectLastWord() {
    let textView = TextView(string: "foo bar")
    #expect(textView.findWordBoundary(at: 5) == NSRange(location: 4, length: 3))
  }

  @Test("Substrings outside the text are nil")
  func substring() {
    let storage = NSTextStorage(string: "abc")
    #expect(storage.substring(from: NSRange(location: 1, length: 2)) == "bc")
    #expect(storage.substring(from: NSRange(location: 2, length: 2)) == nil)
    #expect(storage.substring(from: .notFound) == nil)
  }
}
