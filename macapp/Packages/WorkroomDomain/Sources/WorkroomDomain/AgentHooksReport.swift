import Foundation

/// What `workroom agent-hooks install|remove|status --json` says (#768, #769): the plugin folder,
/// each profile of each program, and the apps that want the hooks (`owners`, bundle ids, or `cli`).
/// As the rest of the model, it decodes leniently: a profile of a program or in a state this build
/// doesn't know is left out, so a newer CLI won't fail the step.
public struct AgentHooksReport: Decodable, Equatable, Sendable {
  /// One profile of one program. `state` is `installed`, `not-installed`, `program-missing` (read
  /// as `notFound`) or `failed` (with its `message`, else "unknown error"). `kept` is a removal's
  /// word that it couldn't reach the profile and kept it for the next removal, so the hooks may
  /// still be installed there, whatever its state says; the CLI writes it only when true.
  public struct Profile: Equatable, Sendable {
    public let agent: CodingAgent
    public let path: String
    public let state: AgentHooksState
    public let changed: Bool
    public let kept: Bool

    public init(
      agent: CodingAgent, path: String, state: AgentHooksState, changed: Bool = false,
      kept: Bool = false
    ) {
      self.agent = agent
      self.path = path
      self.state = state
      self.changed = changed
      self.kept = kept
    }
  }

  public let folder: String
  public let profiles: [Profile]
  public let owners: [String]

  public init(folder: String = "", profiles: [Profile], owners: [String] = []) {
    self.folder = folder
    self.profiles = profiles
    self.owners = owners
  }

  private enum CodingKeys: String, CodingKey {
    case folder, profiles, owners
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    folder = try container.decode(String.self, forKey: .folder)
    profiles = try container.decode([WireProfile].self, forKey: .profiles).compactMap(\.profile)
    owners = try container.decode([String].self, forKey: .owners)
  }

  /// A profile as the CLI writes it: nil `profile` for a program or state this build doesn't know.
  private struct WireProfile: Decodable {
    let profile: Profile?

    private enum CodingKeys: String, CodingKey {
      case agent, path, state, changed, message, kept
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let agent = try container.decode(String.self, forKey: .agent)
      let path = try container.decode(String.self, forKey: .path)
      let state = try container.decode(String.self, forKey: .state)
      let changed = try container.decode(Bool.self, forKey: .changed)
      let message = try container.decodeIfPresent(String.self, forKey: .message)
      let kept = try container.decodeIfPresent(Bool.self, forKey: .kept) ?? false
      guard let program = CodingAgent(rawValue: agent),
        let known = AgentHooksState(wire: state, message: message)
      else {
        profile = nil
        return
      }
      profile = Profile(agent: program, path: path, state: known, changed: changed, kept: kept)
    }
  }
}

/// Where Workroom's hooks stand for one program: a profile's, or the program's on a Mac.
public enum AgentHooksState: Equatable, Sendable {
  /// Not asked yet.
  case checking
  case installed
  case notInstalled
  /// The program isn't on this Mac's PATH, or its config folder isn't there.
  case notFound
  case failed(String)

  /// A profile's `state` as the CLI writes it, with its `message`; nil for one this build doesn't
  /// know.
  init?(wire state: String, message: String?) {
    switch state {
    case "installed": self = .installed
    case "not-installed": self = .notInstalled
    case "program-missing": self = .notFound
    case "failed": self = .failed(message ?? "unknown error")
    default: return nil
    }
  }

  public var isFailed: Bool {
    if case .failed = self { return true }
    return false
  }
}
