import AppKit
import Defaults
import TextEngine

/// What View ▸ Zoom In, Zoom Out and Actual Size do to the focused file tab (⌘+, ⌘-, ⌘0).
enum FileZoomStep {
  case zoomIn, zoomOut, actualSize
}

/// A file tab's caret shape (Settings ▸ Editor ▸ Cursor).
enum EditorCaretShape: String, CaseIterable, Identifiable, Sendable, Defaults.Serializable,
  Defaults.PreferRawRepresentable
{
  case bar
  case block
  case underline
  case hollowBlock

  var id: Self { self }

  var label: String {
    switch self {
    case .bar: return "Bar"
    case .block: return "Block"
    case .underline: return "Underline"
    case .hollowBlock: return "Hollow Block"
    }
  }

  /// The text engine's shape of the same name.
  var caretShape: CaretShape {
    switch self {
    case .bar: return .bar
    case .block: return .block
    case .underline: return .underline
    case .hollowBlock: return .hollowBlock
    }
  }
}

/// Settings ▸ Editor (#895): the font file tabs draw in, its size and line height, the caret, and
/// whether they wrap long lines. They are the editor's own; Settings ▸ Terminal changes none of
/// them.
///
/// A file tab can be zoomed on top of the size, a point at a time (`TerminalTab.fileZoom`), and can
/// wrap on its own (`TerminalTab.softWrapOverride`).
struct EditorTypography: Equatable, Sendable {
  // These defaults are the only ones: each `Defaults` key takes its own from `defaults`.
  /// The font family: the one Workroom bundles until another is chosen.
  var family: String = TerminalFontCatalog.builtInFamily
  /// Points.
  var size: Double = 13
  /// A multiple of the font's own line height.
  var lineHeight: Double = 1
  var caretShape: EditorCaretShape = .bar
  var caretBlinks = true
  /// Whether a file tab wraps long lines unless View ▸ Soft Wrap says otherwise for it.
  var softWrap = true

  /// Every setting at its default: what a user who never opens Settings has.
  static let defaults = EditorTypography()

  /// Every preference these settings are kept in: what Restore Defaults resets.
  static let keys: [Defaults._AnyKey] = [
    .editorFontFamily, .editorFontSize, .editorLineHeight, .editorCaretShape, .editorCaretBlinks,
    .editorSoftWrap,
  ]

  /// The settings as they stand.
  static var current: EditorTypography {
    EditorTypography(
      family: Defaults[.editorFontFamily], size: Defaults[.editorFontSize],
      lineHeight: Defaults[.editorLineHeight], caretShape: Defaults[.editorCaretShape],
      caretBlinks: Defaults[.editorCaretBlinks], softWrap: Defaults[.editorSoftWrap])
  }

  /// The family file tabs draw in. "" was saved when the editor could follow the terminal's font,
  /// and is the bundled one.
  var effectiveFamily: String {
    family.isEmpty ? TerminalFontCatalog.builtInFamily : family
  }

  /// The size file tabs draw at before a tab's zoom.
  var baseSize: Double {
    TerminalTypography.clamp(size, to: TerminalTypography.sizeRange)
  }

  /// The line height file tabs draw at, within the range Settings offers.
  var effectiveLineHeight: Double {
    TerminalTypography.clamp(lineHeight, to: TerminalTypography.lineHeightRange)
  }

  /// The font a file tab zoomed by `zoom` points draws in, at its regular weight. A family this Mac
  /// doesn't have draws in the system's monospaced font.
  func font(zoom: Double) -> NSFont {
    let size = CGFloat(
      TerminalTypography.clamp(baseSize + zoom, to: TerminalTypography.sizeRange))
    let family = effectiveFamily
    let faces = TerminalFontCatalog.faces(of: family)
    let face = TerminalTypography(family: family, weight: TerminalTypography.regularWeight).face(
      bold: false, italicText: false, in: faces)
    var attributes: [NSFontDescriptor.AttributeName: Any] = [.family: family]
    if let face {
      attributes[.face] = face.styleName
      if let wght = face.variationWeight {
        attributes[.variation] = [Self.weightAxisID: wght]
      }
    }
    if let font = NSFont(descriptor: NSFontDescriptor(fontAttributes: attributes), size: size),
      font.familyName == family
    {
      return font
    }
    return .monospacedSystemFont(ofSize: size, weight: .regular)
  }

  /// A tab's zoom after `step` from `zoom`: a point at a time from the size shown, and no further
  /// once the font is as small or as large as it gets.
  func zoom(after step: FileZoomStep, from zoom: Double) -> Double {
    let base = baseSize
    let range = TerminalTypography.sizeRange
    // A zoom from before the base size changed can take the size past an end, where the font
    // stops: step from the size the tab shows, so each step shows.
    // A step that can't show leaves the zoom as it is, so its command is off.
    let shown = min(max(base + zoom, range.lowerBound), range.upperBound)
    switch step {
    case .zoomIn: return shown + 1 <= range.upperBound ? shown + 1 - base : zoom
    case .zoomOut: return shown - 1 >= range.lowerBound ? shown - 1 - base : zoom
    case .actualSize: return 0
    }
  }

  /// The `wght` axis' identifier, `'wght'` as a four-character code, which an `NSFontDescriptor`
  /// variation is keyed by.
  private static let weightAxisID: NSNumber = 0x7767_6874
}
