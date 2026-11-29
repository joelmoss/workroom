import Foundation

/// A coding agent Workroom knows by name: Claude Code or Codex. Its raw value is the program's
/// name as its hooks and `workroom agent-hooks --json` give it, and its executable.
public enum CodingAgent: String, Codable, CaseIterable, Hashable, Sendable {
  case claude
  case codex

  /// Its name in copy and tooltips: "Claude Code", "Codex".
  public var name: String {
    switch self {
    case .claude: "Claude Code"
    case .codex: "Codex"
    }
  }

  /// From a name a program reports for itself: its hooks' (`claude`, `codex`), or the app its
  /// status records name (`claude-code`, `Claude Code`), in any case; nil for any other program.
  public init?(reportedName: String) {
    let name = reportedName.lowercased()
    if name == "claude" || name.hasPrefix("claude-") || name == "claude code" {
      self = .claude
    } else if name == "codex" || name.hasPrefix("codex-") {
      self = .codex
    } else {
      return nil
    }
  }
}
