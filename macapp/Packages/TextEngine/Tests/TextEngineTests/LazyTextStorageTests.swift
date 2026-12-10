import AppKit
import Testing

@testable import TextEngine

@Suite("Lazy text storage")
@MainActor
struct LazyTextStorageTests {
  static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

  /// The fonts the storage holds over `text`'s paragraph, after one edit at its start.
  func fontsAfterEdit(_ storage: NSTextStorage) -> Set<String> {
    let text = "let x = 1 // 日本語 Ελληνικά"
    storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
    storage.setAttributes([.font: Self.font], range: NSRange(location: 0, length: storage.length))
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "a")
    storage.ensureAttributesAreFixed(in: NSRange(location: 0, length: storage.length))
    var fonts: Set<String> = []
    storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) {
      value, _, _ in
      if let font = value as? NSFont { fonts.insert(font.fontName) }
    }
    return fonts
  }

  @Test("An edit doesn't fix attributes across its paragraph")
  func noParagraphWideFixing() {
    #expect(LazyTextStorage().fixesAttributesLazily)
    // The stock storage gives the Japanese and Greek their fallback fonts across the paragraph:
    // the work that costs 14–17 ms a keystroke in a long line.
    #expect(fontsAfterEdit(NSTextStorage()).count > 1)
    // Ours leaves the paragraph alone; Core Text still falls back when it typesets.
    #expect(fontsAfterEdit(LazyTextStorage()) == [Self.font.fontName])
  }

  @Test("Edits and attributes read back as in a plain storage")
  func behavesAsStorage() {
    let storage = LazyTextStorage(text: "héllo\nwörld 🚀")
    var edits: [(NSTextStorageEditActions, NSRange, Int)] = []
    let delegate = EditRecorder { edits.append(($0, $1, $2)) }
    storage.delegate = delegate
    storage.replaceCharacters(in: NSRange(location: 6, length: 5), with: "there")
    storage.addAttribute(.font, value: Self.font, range: NSRange(location: 0, length: 5))
    #expect(storage.string == "héllo\nthere 🚀")
    #expect(storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont == Self.font)
    #expect(storage.attribute(.font, at: 7, effectiveRange: nil) == nil)
    #expect(edits.count == 2)
    #expect(edits.first?.0 == .editedCharacters)
    #expect(edits.first?.1 == NSRange(location: 6, length: 5))
    #expect(edits.last?.0 == .editedAttributes)
  }

  /// The storage keeps its string between edits, read once per edit rather than per call, so
  /// every edit, however it is made, must be read back.
  @Test("The string reads back every edit, however it is made")
  func stringFollowsEdits() {
    let storage = LazyTextStorage(text: "one\ntwo")
    #expect(storage.string == "one\ntwo")
    storage.replaceCharacters(in: NSRange(location: 0, length: 3), with: "1")
    #expect(storage.string == "1\ntwo")
    storage.mutableString.append(" 🚀")
    #expect(storage.string == "1\ntwo 🚀")
    storage.setAttributedString(NSAttributedString(string: "fresh"))
    #expect(storage.string == "fresh")
    storage.addAttribute(.font, value: Self.font, range: NSRange(location: 0, length: 5))
    #expect(storage.string == "fresh")
    #expect((storage.string as NSString).length == storage.length)
  }

  /// `length` and `attributedSubstring(from:)` read the storage's own text, not `string`: each
  /// must still follow every edit, with the attributes on its part.
  @Test("A part of the text reads back with its attributes after edits")
  func substringFollowsEdits() {
    let storage = LazyTextStorage(text: "héllo\nwörld")
    storage.replaceCharacters(in: NSRange(location: 6, length: 5), with: "there 🚀")
    storage.addAttribute(.font, value: Self.font, range: NSRange(location: 6, length: 5))
    #expect(storage.length == ("héllo\nthere 🚀" as NSString).length)
    let part = storage.attributedSubstring(from: NSRange(location: 4, length: 6))
    #expect(part.string == "o\nther")
    #expect(part.attribute(.font, at: 0, effectiveRange: nil) == nil)
    #expect(part.attribute(.font, at: 2, effectiveRange: nil) as? NSFont == Self.font)
  }
}

private final class EditRecorder: NSObject, NSTextStorageDelegate {
  let record: (NSTextStorageEditActions, NSRange, Int) -> Void
  init(_ record: @escaping (NSTextStorageEditActions, NSRange, Int) -> Void) {
    self.record = record
  }

  func textStorage(
    _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
    range editedRange: NSRange, changeInLength delta: Int
  ) {
    record(editedMask, editedRange, delta)
  }
}
