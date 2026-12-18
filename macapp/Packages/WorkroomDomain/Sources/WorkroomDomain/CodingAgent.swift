import Foundation

/// A coding agent Workroom works with: Claude Code, Codex, Pi or Oh My Pi. Its raw value is the
/// program's name in its hooks' reports, in `workroom agent-hooks`'s envelope and as its
/// executable (`claude`, `codex`, `pi`, `omp`).
public enum CodingAgent: String, Codable, CaseIterable, Hashable, Sendable {
  case claude
  case codex
  /// Pi (pi.dev), which reports through Workroom's extension rather than a hooks plugin.
  case pi
  /// Oh My Pi (omp.sh), a fork of Pi that loads the same extension.
  case omp

  /// Its name in copy and tooltips, as in the tool logo registry.
  public var name: String {
    switch self {
    case .claude: "Claude Code"
    case .codex: "Codex"
    case .pi: "Pi"
    case .omp: "Oh My Pi"
    }
  }

  /// From a name a program reports for itself: its hooks' (`claude`, `codex`, `pi`, `omp`), or the
  /// app its status records name (`claude-code`, `Claude Code`, `oh-my-pi`), in any case; nil for
  /// any other program. Pi's is matched whole: other programs' names start with those two letters.
  public init?(reportedName: String) {
    let name = reportedName.lowercased()
    if name == "claude" || name.hasPrefix("claude-") || name == "claude code" {
      self = .claude
    } else if name == "codex" || name.hasPrefix("codex-") {
      self = .codex
    } else if name == "pi" {
      self = .pi
    } else if name == "omp" || name == "oh-my-pi" || name == "oh my pi" {
      self = .omp
    } else {
      return nil
    }
  }

  /// Every agent's name as a sentence lists them: "Claude Code, Codex, Pi and Oh My Pi".
  public static let namesWithAnd = listed(allCases.map(\.name), joinedBy: "and")

  /// The same, as alternatives: "Claude Code, Codex, Pi or Oh My Pi".
  public static let namesWithOr = listed(allCases.map(\.name), joinedBy: "or")

  /// `names` as a sentence lists them: "A", "A and B", "A, B and C".
  public static func listed(_ names: [String], joinedBy word: String) -> String {
    guard let last = names.last else { return "" }
    let rest = names.dropLast()
    return rest.isEmpty ? last : "\(rest.joined(separator: ", ")) \(word) \(last)"
  }
}
