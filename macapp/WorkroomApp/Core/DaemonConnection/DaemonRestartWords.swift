import Foundation
import WorkroomDomain

/// What a daemon restart says (`DaemonRestart`): its questions, its progress and its results.
extension DaemonRestart {
  // MARK: Questions

  static let restartConfirmation = Confirmation(
    kind: .restart,
    title: "Restart the daemon?",
    message:
      "Your terminals keep running. They pause for a moment while a new daemon takes them over.",
    confirmButton: "Restart Daemon",
    plan: nil)

  static let confirmationTitle = "Restart the daemon and end its terminals?"
  static let confirmButton = "End Terminals and Restart"

  static func confirmation(_ why: SessionsWouldEnd, plan: DaemonRestartPlan) -> Confirmation {
    Confirmation(
      kind: .endTerminals,
      title: confirmationTitle,
      message: reasonSentence(why.reason) + "\n\n" + planSentences(plan),
      confirmButton: confirmButton,
      plan: plan)
  }

  /// Why the daemon can't keep its terminals, in one plain sentence.
  static func reasonSentence(_ reason: SessionsWouldEnd.Reason) -> String {
    switch reason {
    case .repositoryBusy: "A repository command is still running, or the daemon is stuck."
    case .filesystemStuck: "A file lookup is stuck on a mount."
    case .sessionsBusy: "A terminal is being ended or repainted."
    case .handOffInProgress: "Another restart is already under way."
    case .predatesHandOff: "The running daemon is too old to hand its terminals over."
    case .unresponsive: "The daemon isn't answering."
    case .failed, .other: "The daemon can't hand its terminals over to a new one right now."
    }
  }

  /// What restarting does to the terminals open here.
  static func planSentences(_ plan: DaemonRestartPlan) -> String {
    let ends = "Restarting ends every terminal on this Mac."
    guard !plan.isEmpty else { return ends + " None is open in Workroom now." }
    var parts: [String] = []
    if !plan.agents.isEmpty {
      let names = plan.agents
      if names.count <= 3, Set(names).count == names.count {
        parts.append(
          list(names) + " will resume where \(names.count == 1 ? "it was" : "they were")")
      } else {
        parts.append("\(names.count) coding agents will resume where they were")
      }
    }
    if plan.shells > 0 {
      parts.append(
        plan.shells == 1
          ? "1 terminal will start a new shell" : "\(plan.shells) terminals will start new shells")
    }
    if plan.runs > 0 {
      parts.append(
        plan.runs == 1 ? "1 run command will stop" : "\(plan.runs) run commands will stop")
    }
    let sentence = list(parts)
    return ends + " " + sentence.prefix(1).uppercased() + sentence.dropFirst() + "."
  }

  /// "a", "a and b", "a, b, and c".
  private static func list(_ items: [String]) -> String {
    switch items.count {
    case 0: ""
    case 1: items[0]
    case 2: "\(items[0]) and \(items[1])"
    default: items.dropLast().joined(separator: ", ") + ", and " + items[items.count - 1]
    }
  }

  // MARK: Progress

  nonisolated static let restartingTitle = "Restarting the daemon…"

  /// The Done button that puts a result away.
  static let doneButton = "Done"

  // MARK: Results

  /// What a restart that went in says. `plan` is the panes it attached again.
  static func resultText(_ outcome: DaemonRestartReport.Outcome, plan: DaemonRestartPlan) -> String
  {
    let lead = outcome == .started ? "Daemon started." : "Daemon restarted."
    let reopened = reopenedText(plan)
    if !reopened.isEmpty { return lead + " " + reopened }
    return outcome == .keptSessions ? lead + " Terminals kept." : lead
  }

  /// What became of the panes attached again: the agents resuming, else the terminals reopened;
  /// "" when none was.
  static func reopenedText(_ plan: DaemonRestartPlan) -> String {
    if !plan.agents.isEmpty {
      let count = plan.agents.count
      return "\(count) \(count == 1 ? "agent" : "agents") resuming."
    }
    if plan.shells > 0 {
      return plan.shells == 1 ? "1 terminal reopened." : "\(plan.shells) terminals reopened."
    }
    return ""
  }

  nonisolated static let failureTitle = "Couldn't restart the daemon"

  /// A result's first sentence, and the rest ("" when there is none).
  nonisolated static func splitResult(_ text: String) -> (String, String) {
    guard let end = text.range(of: ". ") else { return (text, "") }
    return (String(text[..<end.lowerBound]) + ".", String(text[end.upperBound...]))
  }

  /// `text` as a sentence: the CLI's messages start lower case and end without a full stop, and
  /// the reopened terminals' sentence may follow one.
  static func sentence(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.first else { return trimmed }
    let capitalized = first.uppercased() + trimmed.dropFirst()
    guard let last = capitalized.last, !".!?".contains(last) else { return capitalized }
    return capitalized + "."
  }
}

extension DaemonRestart.Step {
  /// What the restart is doing, under "Restarting the daemon…".
  var text: String {
    switch self {
    case .handingOver: "Handing terminals over…"
    case .endingTerminals: "Ending terminals…"
    case .reopening: "Reopening terminals…"
    }
  }
}

extension DaemonRestart.State {
  /// What the restart shows: its headline and the line under it. Idle and a question show none.
  var headline: (title: String, detail: String)? {
    switch self {
    case .idle, .confirming: nil
    case .restarting(let step): (DaemonRestart.restartingTitle, step.text)
    case .done(let text):
      DaemonRestart.splitResult(text)
    case .failed(let message): (DaemonRestart.failureTitle, message)
    }
  }
}

extension DaemonRestart.Status {
  var text: String {
    switch self {
    case .checking: "Checking…"
    case .running: "Running"
    case .notRunning: "Not running"
    case .restarting: "Restarting…"
    }
  }

  var help: String {
    switch self {
    case .checking: "Checking whether the daemon is running."
    case .running(let pid): "The daemon is running as process \(pid)."
    case .notRunning: "No daemon is running. Workroom starts one when you open a terminal."
    case .restarting: "The daemon is restarting."
    }
  }
}
