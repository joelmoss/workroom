/// The file tab whose editor takes the keyboard when it shows: a file the Files tree just made
/// (#902, Q9), which the user is about to type into. One at a time; the editor that shows it
/// takes the request (`take`).
@MainActor
enum FileEditorFocus {
  private static var pending: FileDocuments.Key?

  /// The next editor to show `key` takes the keyboard.
  static func request(_ key: FileDocuments.Key) { pending = key }

  /// Whether an editor showing `key` should take the keyboard; true once.
  static func take(_ key: FileDocuments.Key) -> Bool {
    guard pending == key else { return false }
    pending = nil
    return true
  }
}
