import DaemonConnection
import Foundation

/// Whether a pane shows a request banner (#771): while Settings ▸ Labs ▸ Agents is on and its
/// session's daemon holds a request for an answer. The banner goes as the status event that ends
/// the hold arrives, whichever surface answered it, or the terminal.
enum AgentPaneBanner {
  /// The request `session`'s pane shows; nil for none.
  static func request(for session: AgentSession?, labOn: Bool) -> AgentRequest? {
    guard labOn, let session, let held = session.detail.held else { return nil }
    let program = AgentProgram(hook: held.program, app: session.detail.agent?.program)
    return AgentRequest(held, program: program, canAnswer: session.canAnswer)
  }
}
