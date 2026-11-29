import DaemonConnection
import Foundation
import OSLog
import WorkroomDomain

/// Sends a waiting row's answer (#770, #771): what every answering surface (the tab's rows, the
/// panel's preview, the pane's banner, the notification's actions and the 1–3 keys) calls. The
/// first answer from anywhere wins; the others' buttons go when the status event that follows it
/// clears the request, so nothing here hides them by itself.
@MainActor
protocol AgentAnswering {
  /// Answers `session`'s held request with `answer`, whose `heldID` names the request it answers.
  func answer(_ answer: AgentAnswer, for session: AgentSession)
}

/// Sends nothing: a test process's answerer, which must never reach the developer's daemon.
struct NoAgentAnswering: AgentAnswering {
  func answer(_ answer: AgentAnswer, for session: AgentSession) {}
}

/// The app's answerer: the ProgramStatus service's `answer` on the session's host, over the
/// connection program status already has (never a new one). A `stale` reply says another answer
/// came first or the request went: the status event on its way clears the buttons, so nothing is
/// said. `unsupported` is a daemon from before answering (the app only sends decisions the request
/// offers): that host's rows lose their buttons and offer Go to Terminal.
struct DaemonAgentAnswering: AgentAnswering {
  /// The session's host's connection. A seam for tests.
  var connection: @Sendable (HostID) async throws -> any HostServiceConnection = { host in
    try await HostConnectionManager.shared.programStatus(host: host)
  }
  /// Told when a host's daemon can't be answered.
  var cannotAnswer: @MainActor (HostID) -> Void = { AgentsDirectory.shared.markCannotAnswer($0) }

  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "agents")

  func answer(_ answer: AgentAnswer, for session: AgentSession) {
    let (connection, cannotAnswer) = (self.connection, self.cannotAnswer)
    let (host, id, held, decision) = (session.host, session.id, answer.heldID, answer.wire)
    Task { @MainActor in
      do {
        try await connection(host).answer(session: id, held: held, decision: decision)
      } catch let error as ProgramStatusAnswerError {
        switch error {
        case .stale, .unknownSession: break
        case .unsupported: cannotAnswer(host)
        case .refused(let why):
          Self.logger.error("answer refused: \(why, privacy: .public)")
        }
      } catch {
        // The link is down: the row is stale, and the reconnect's snapshot says what is held.
        Self.logger.info("answer not sent: \(error.localizedDescription, privacy: .public)")
      }
    }
  }
}

/// The app's one answerer, which every Agents surface calls. A seam: the UI-test fixture's agents
/// (`-WorkroomUITestAgents 1`) answer as a daemon would, and a test process sends nothing.
@MainActor
enum AgentAnswerers {
  static var shared: any AgentAnswering = {
    #if DEBUG
      if UITestFixture.agents { return UITestFixture.AgentsAnswering() }
    #endif
    if AppEnvironment.current.isTestProcess { return NoAgentAnswering() }
    return DaemonAgentAnswering()
  }()
}

// MARK: - Replying in your own words

/// How a reply went.
enum AgentReplyOutcome: Equatable {
  case sent
  /// Not sent, with why in the app's words.
  case failed(String)
}

/// Types a reply into a coding agent's session (#754's "Replying in your own words"): the text,
/// then Return, as if typed, with no tab needed. Never focuses the terminal or clears its mark.
@MainActor
protocol AgentReplying {
  func reply(_ text: String, to session: AgentSession) async -> AgentReplyOutcome
}

/// Sends nothing: a test process's replier.
struct NoAgentReplying: AgentReplying {
  func reply(_ text: String, to session: AgentSession) async -> AgentReplyOutcome { .sent }
}

/// The app's replier: the terminal API's `terminal.send` with `enter`, on the session's host, over
/// the connection program status already has, as `workroom send --enter` types.
struct DaemonAgentReplying: AgentReplying {
  var connection: @Sendable (HostID) async throws -> any HostServiceConnection = { host in
    try await HostConnectionManager.shared.programStatus(host: host)
  }

  func reply(_ text: String, to session: AgentSession) async -> AgentReplyOutcome {
    do {
      let outcome = try await connection(session.host).sendText(
        session.id, text: text, enter: true)
      return Self.outcome(outcome)
    } catch {
      return .failed(
        session.host == .local
          ? "Workroom couldn't reach this terminal. Try again in a moment."
          : "Its host isn't connected, so the reply wasn't sent.")
    }
  }

  /// `terminal.send`'s outcome in the app's words.
  static func outcome(_ outcome: TerminalSendOutcome) -> AgentReplyOutcome {
    switch outcome {
    case .sent: return .sent
    case .unsupported:
      return .failed("This terminal's host runs an older Workroom that can't take replies.")
    case .refused(let kind, let message):
      switch kind {
      case "TargetNotFound", "SessionEnded": return .failed("This terminal has ended.")
      case "Busy": return .failed("Workroom is updating this terminal's host. Try again.")
      case "TooLarge": return .failed("The reply is too long to send. Keep it under 1 MB.")
      default: return .failed(message.isEmpty ? "The reply wasn't sent." : message)
      }
    }
  }
}

/// The app's one replier, which the reply fields call. A seam, as `AgentAnswerers` is.
@MainActor
enum AgentRepliers {
  static var shared: any AgentReplying = {
    #if DEBUG
      if UITestFixture.agents { return UITestFixture.AgentsReplying() }
    #endif
    if AppEnvironment.current.isTestProcess { return NoAgentReplying() }
    return DaemonAgentReplying()
  }()
}

// MARK: - Keys

/// Which keys answer a waiting row: 1, 2 and 3 its first three answers, in the order its buttons
/// show them. A row with more answers (a question with four options) has buttons for the rest, with
/// no key.
enum AgentAnswerKeys {
  /// How many answers have a key.
  static let count = 3

  /// The key for the answer at `index` among a row's answers: "1"–"3", nil after the third.
  static func key(at index: Int) -> String? {
    (0..<count).contains(index) ? String(index + 1) : nil
  }

  /// The answer digit `digit` (1-based) gives on `row`; nil when it has no answer there.
  static func answer(forDigit digit: Int, in row: AgentRow) -> AgentAnswer? {
    guard (1...count).contains(digit), digit <= row.answers.count else { return nil }
    return row.answers[digit - 1]
  }
}
