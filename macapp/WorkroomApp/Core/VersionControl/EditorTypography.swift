import AppKit
import Defaults

/// What View ▸ Zoom In, Zoom Out and Actual Size do to the focused file tab (⌘+, ⌘-, ⌘0).
enum FileZoomStep {
  case zoomIn, zoomOut, actualSize
}

/// Settings ▸ Editor (#895): the font file tabs draw in, and whether they wrap long lines.
///
/// The font follows the terminal's (Settings ▸ Terminal) until one is chosen here, its family and
/// weight, and so does its size, so a new user's file tabs and terminals look alike. A file tab
/// can be zoomed on top of it, a point at a time (`TerminalTab.fileZoom`), and can wrap on its own
/// (`TerminalTab.softWrapOverride`).
struct EditorTypography: Equatable, Sendable {
  /// The font family; "" follows the terminal's.
  var family: String = ""
  /// Points; nil follows the terminal's size.
  var size: Double? = nil
  /// Whether a file tab wraps long lines unless View ▸ Soft Wrap says otherwise for it.
  var softWrap = true

  /// Every setting at its default: what a user who never opens Settings has.
  static let defaults = EditorTypography()

  /// Every preference these settings are kept in: what Restore Defaults resets.
  static let keys: [Defaults._AnyKey] = [.editorFontFamily, .editorFontSize, .editorSoftWrap]

  /// The settings as they stand.
  static var current: EditorTypography {
    EditorTypography(
      family: Defaults[.editorFontFamily], size: Defaults[.editorFontSize],
      softWrap: Defaults[.editorSoftWrap])
  }

  /// The family file tabs draw in: the chosen one, or the terminal's.
  func effectiveFamily(terminal: TerminalTypography) -> String {
    family.isEmpty ? terminal.effectiveFamily : family
  }

  /// The size file tabs draw at before a tab's zoom: the chosen one, or the terminal's.
  func baseSize(terminal: TerminalTypography) -> Double {
    TerminalTypography.clamp(size ?? terminal.size, to: TerminalTypography.sizeRange)
  }

  /// The font a file tab zoomed by `zoom` points draws in. A family this Mac doesn't have draws in
  /// the system's monospaced font.
  func font(zoom: Double, terminal: TerminalTypography = .current) -> NSFont {
    let size = CGFloat(
      TerminalTypography.clamp(
        baseSize(terminal: terminal) + zoom, to: TerminalTypography.sizeRange))
    let family = effectiveFamily(terminal: terminal)
    // Following the terminal's font takes its weight too; a family of the editor's own is drawn
    // at its regular weight.
    let weight = self.family.isEmpty ? terminal.weight : TerminalTypography.regularWeight
    let faces = TerminalFontCatalog.faces(of: family)
    let face = TerminalTypography(family: family, weight: weight).face(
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
  func zoom(after step: FileZoomStep, from zoom: Double, terminal: TerminalTypography = .current)
    -> Double
  {
    let base = baseSize(terminal: terminal)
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
