import AppKit
import Foundation
import WorkroomDomain

/// What an ended or past conversation's menu copies (#772): its session id, and the command that
/// resumes it. The Agents tab offers no action on the transcript file itself.
@MainActor
enum AgentTranscripts {
  static func copySessionID(_ conversation: AgentConversation) {
    copy(conversation.sessionID)
  }

  /// Copy Resume Command: `cd` to its folder and the command, each word quoted for the shell.
  /// False when its parts don't check out, so there is nothing safe to copy.
  @discardableResult
  static func copyResumeCommand(_ conversation: AgentConversation, fallbackCWD: String? = nil)
    -> Bool
  {
    guard let command = AgentResumeCommand(conversation, fallbackCWD: fallbackCWD) else {
      return false
    }
    copy(command.shellLine)
    return true
  }

  private static func copy(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
  }
}
