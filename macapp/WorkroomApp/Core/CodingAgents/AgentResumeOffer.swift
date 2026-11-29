import Foundation

/// What Resume does with an ended or past conversation now, or why it can't (#772), for its
/// button, its menu item and their tooltip (`AgentsNavigator.resumeOffer`).
enum AgentResumeOffer: Equatable, Sendable {
  /// A new tab in the workroom a window lists for it.
  case workroom
  /// A new standalone terminal in `folder` (ADR 0077): no window lists a workroom for this Mac's
  /// folder, and a terminal needs no project.
  case standalone(folder: String)
  case unavailable(Reason)

  enum Reason: Equatable, Sendable {
    /// A Resume of it is under way.
    case resuming
    /// Its folder on this Mac has gone.
    case folderGone
    /// It ran on a host where no window lists a workroom for its folder; a standalone terminal
    /// can't open there, as they are this Mac's only.
    case noWorkroomOnHost
    /// No window is open to resume it in.
    case noWindow
    /// Its command or folder doesn't check out, so there is nothing safe to run.
    case noCommand
  }

  var isAvailable: Bool {
    if case .unavailable = self { return false }
    return true
  }

  /// The Resume button's tooltip for `program`, on a host (`isRemote`) or this Mac.
  func help(program: AgentProgram, isRemote: Bool) -> String {
    switch self {
    case .workroom:
      let place = isRemote ? "on its host" : "in its folder"
      return "Open a new terminal in its workroom and take up this \(program.name) conversation "
        + "again, \(place)"
    case .standalone(let folder):
      return "Open a new terminal outside any project in "
        + "\((folder as NSString).abbreviatingWithTildeInPath) and take up this \(program.name) "
        + "conversation again"
    case .unavailable(.resuming):
      return "Resuming this conversation…"
    case .unavailable(.folderGone):
      return "The folder this conversation ran in is gone, so it can't be resumed here. Copy its "
        + "resume command to run it yourself."
    case .unavailable(.noWorkroomOnHost):
      return "Its host has no workroom open for the folder it ran in. Open one there, or copy its "
        + "resume command to run it yourself."
    case .unavailable(.noWindow):
      return "Open a window to resume this conversation in."
    case .unavailable(.noCommand):
      return "This conversation's resume command doesn't check out. Copy its session ID to "
        + "resume it yourself."
    }
  }
}

/// Whether a folder on this Mac is there, each answer kept for `ttl`: the Agents rows ask on
/// every redraw, and a stat of a slow or network disk on every redraw would stall them. A folder
/// that goes, or comes back, is seen within `ttl`.
@MainActor
final class AgentFolderCheck {
  static let shared = AgentFolderCheck()

  nonisolated static let ttl: TimeInterval = 10
  var now: () -> Date = { Date() }
  var isDirectory: (String) -> Bool = { path in
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
      && isDirectory.boolValue
  }
  private var answers: [String: (exists: Bool, at: Date)] = [:]

  func exists(_ path: String) -> Bool {
    let now = now()
    if let answer = answers[path], now.timeIntervalSince(answer.at) < Self.ttl {
      return answer.exists
    }
    let exists = isDirectory(path)
    // Kept small: only the folders the rows on screen name.
    if answers.count > 512 { answers.removeAll() }
    answers[path] = (exists, now)
    return exists
  }
}
