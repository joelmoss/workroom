import AppKit

/// The text storage a ``TextView`` makes for itself (ADR 0087).
///
/// `NSTextStorage` fixes attributes across the whole paragraph after every edit
/// (`invalidateAttributes(in:)` grows the range to its paragraphs). Code has no paragraph styles or
/// attachments to fix, and in a long line that scan costs 14–17 ms a keystroke (the text engine
/// spike, `docs/designs/file-tab-text-engine-spike`). This storage fixes attributes lazily and skips
/// the paragraph-wide invalidation. Fonts for scripts the text's font lacks still draw, because
/// Core Text does its own font fallback when it typesets.
public final class LazyTextStorage: NSTextStorage {
  private let backing = NSMutableAttributedString()

  public override init() {
    super.init()
  }

  /// A storage holding `text`, with no attributes.
  public convenience init(text: String) {
    self.init()
    backing.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  required init?(
    pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType
  ) {
    super.init(pasteboardPropertyList: propertyList, ofType: type)
  }

  public override var string: String { backing.string }

  // `NSAttributedString`'s own `length` and `attributedSubstring(from:)` read `string`, which
  // copies the whole text (`NSTextStorage.text`); the engine calls them per line.
  public override var length: Int { backing.length }

  public override func attributedSubstring(from range: NSRange) -> NSAttributedString {
    backing.attributedSubstring(from: range)
  }

  /// The text itself, not bridged: see `NSTextStorage.text`.
  var backingText: NSString { backing.mutableString }

  public override func attributes(
    at location: Int, effectiveRange range: NSRangePointer?
  ) -> [NSAttributedString.Key: Any] {
    backing.attributes(at: location, effectiveRange: range)
  }

  public override func replaceCharacters(in range: NSRange, with str: String) {
    beginEditing()
    backing.replaceCharacters(in: range, with: str)
    edited(.editedCharacters, range: range, changeInLength: (str as NSString).length - range.length)
    endEditing()
  }

  public override func setAttributes(_ attrs: [NSAttributedString.Key: Any]?, range: NSRange) {
    beginEditing()
    backing.setAttributes(attrs, range: range)
    edited(.editedAttributes, range: range, changeInLength: 0)
    endEditing()
  }

  public override var fixesAttributesLazily: Bool { true }

  /// Code has no paragraph styles or attachments to fix, so the paragraph-wide scan is skipped.
  public override func invalidateAttributes(in range: NSRange) {}
}
