import Defaults
import Foundation

/// Settings ▸ Editor's Auto Save (#931): when file tabs save their changes without ⌘S.
struct FileAutoSave: Equatable, Sendable {
  enum Mode: String, CaseIterable, Identifiable, Sendable, Defaults.Serializable,
    Defaults.PreferRawRepresentable
  {
    case off
    case afterDelay
    case onFocusChange
    case onWindowChange

    var id: Self { self }

    var label: String {
      switch self {
      case .off: "Off"
      case .afterDelay: "After Delay"
      case .onFocusChange: "On Focus Change"
      case .onWindowChange: "On Window Change"
      }
    }

    /// The caption Settings shows under the picker.
    var detail: String {
      switch self {
      case .off: "Files save only when you choose File ▸ Save."
      case .afterDelay: "A file saves once you stop typing for the delay below."
      case .onFocusChange:
        "A file saves when its tab loses the keyboard to another tab, pane, window or app. "
          + "Closing its tab or window saves it without asking."
      case .onWindowChange: "Files save when you switch to another window or app."
      }
    }
  }

  /// What prompts an auto save.
  enum Trigger: Sendable {
    /// After Delay's wait since the last edit ran out.
    case delay
    /// A text view showing the file lost the keyboard, or went.
    case focusChange
    /// A window resigned main, or the app resigned active.
    case windowChange

    /// Whether `mode` saves on this trigger. On Focus Change saves on a window change too.
    func saves(in mode: Mode) -> Bool {
      switch self {
      case .delay: mode == .afterDelay
      case .focusChange: mode == .onFocusChange
      case .windowChange: mode == .onFocusChange || mode == .onWindowChange
      }
    }
  }

  var mode: Mode
  /// After Delay's wait after the last edit.
  var delay: Duration

  /// After Delay's default wait, in milliseconds.
  static let defaultDelay = 1000
  /// The waits Settings offers, in milliseconds.
  static let delayRange = 100...600_000

  static let off = FileAutoSave(mode: .off, delay: .milliseconds(defaultDelay))

  /// The preferences as they stand, the delay clamped to `delayRange`.
  static var current: FileAutoSave {
    FileAutoSave(
      mode: Defaults[.editorAutoSave],
      delay: .milliseconds(clampedDelay(Defaults[.editorAutoSaveDelay])))
  }

  /// `milliseconds` within `delayRange`.
  static func clampedDelay(_ milliseconds: Int) -> Int {
    min(max(milliseconds, delayRange.lowerBound), delayRange.upperBound)
  }
}
