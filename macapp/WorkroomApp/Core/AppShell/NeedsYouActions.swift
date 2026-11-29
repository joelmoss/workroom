import DaemonConnection
import Foundation
import UserNotifications
import WorkroomDomain

/// The request a "needs you" banner can answer (#771): taken from the session's held request as
/// the banner posts, and carried in its `userInfo`, so an action answers the request the banner
/// showed and never one that came after it.
struct NeedsYouAnswer: Equatable {
  enum Offer: Equatable {
    /// Allow and Deny.
    case permission
    /// A question's options, at most three, by label.
    case question([String])
  }

  let session: UUID
  let host: HostID
  let heldID: String
  let offer: Offer
}

/// The "needs you" banner's answer actions (#771): Allow and Deny for a permission request the
/// daemon holds and Workroom can answer, a question's options when it has three or fewer, and only
/// Open (the banner's own click) for a question with more, one only the terminal can answer, or
/// with Settings ▸ Labs ▸ Agents off. Always allow isn't offered on a banner: what it covers
/// beyond the request can't be shown there, and it is never left unsaid.
///
/// The actions answer through `AgentAnswerers`, as every other surface does: the first answer
/// anywhere wins, and the others' buttons go when the status event that ends the hold arrives
/// (the banner itself is withdrawn as its request resolves, `ProgramStatusAlerts.resolve`).
enum NeedsYouActions {
  /// The category of a permission request's banner: Allow and Deny. Registered once, at launch.
  static let permissionCategory = "agents.needsYou.permission"
  /// A question's banner's category, one per request: its options are its actions' titles.
  static let questionCategoryPrefix = "agents.needsYou.question."
  static let allowAction = "agents.answer.allow"
  static let denyAction = "agents.answer.deny"
  static let optionActionPrefix = "agents.answer.option."
  /// The most options a banner offers; a question with more offers only Open.
  static let maxOptions = 3

  // `userInfo` keys.
  static let sessionKey = "agentSession"
  static let hostKey = "agentHost"
  static let heldKey = "agentHeld"

  /// What a banner for `held`, in `session` on `host`, can answer; nil for only Open.
  static func answer(
    for held: ProgramStatusHeld?, session: UUID, host: HostID, labOn: Bool
  ) -> NeedsYouAnswer? {
    guard labOn, let held, held.answerable else { return nil }
    switch held.kind {
    case .permission:
      return NeedsYouAnswer(session: session, host: host, heldID: held.id, offer: .permission)
    case .question:
      guard (1...maxOptions).contains(held.options.count) else { return nil }
      return NeedsYouAnswer(
        session: session, host: host, heldID: held.id,
        offer: .question(held.options.map(\.label)))
    }
  }

  /// The banner's answer for the "needs you" alert `episode` (`ProgramStatusAlerts.episode`), as
  /// its session's daemon holds it now.
  @MainActor
  static func answer(
    forEpisode episode: String, monitor: ProgramStatusMonitor = .shared,
    labOn: Bool = AgentsLab.shared.isOn,
    canAnswer: (UUID) -> Bool = {
      AgentsDirectory.shared.session($0)?.canAnswer ?? true
    }
  ) -> NeedsYouAnswer? {
    let parts = episode.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count >= 2, let session = UUID(uuidString: String(parts[1])),
      let status = monitor.sessions[session], canAnswer(session)
    else { return nil }
    return answer(for: status.detail.held, session: session, host: status.host, labOn: labOn)
  }

  static func categoryIdentifier(_ answer: NeedsYouAnswer) -> String {
    switch answer.offer {
    case .permission: permissionCategory
    case .question: questionCategoryPrefix + answer.heldID
    }
  }

  static func userInfo(_ answer: NeedsYouAnswer) -> [String: String] {
    [sessionKey: answer.session.uuidString, hostKey: encode(answer.host), heldKey: answer.heldID]
  }

  /// The answer an action gives; nil for the banner's own click or its dismissal.
  static func decision(forAction identifier: String) -> AgentAnswerDecision? {
    switch identifier {
    case allowAction: return .allow
    case denyAction: return .deny
    default:
      guard identifier.hasPrefix(optionActionPrefix),
        let index = Int(identifier.dropFirst(optionActionPrefix.count))
      else { return nil }
      return .option(index)
    }
  }

  /// The session, host and held request a banner's `userInfo` names.
  static func target(from userInfo: [AnyHashable: Any]) -> (
    session: UUID, host: HostID, heldID: String
  )? {
    guard let session = (userInfo[sessionKey] as? String).flatMap(UUID.init(uuidString:)),
      let host = (userInfo[hostKey] as? String).flatMap(decode),
      let held = userInfo[heldKey] as? String, !held.isEmpty
    else { return nil }
    return (session, host, held)
  }

  /// Answers the request a banner's action named, through the app's answerer.
  @MainActor
  static func respond(
    action identifier: String, userInfo: [AnyHashable: Any],
    answerer: any AgentAnswering = AgentAnswerers.shared
  ) -> Bool {
    guard let decision = decision(forAction: identifier), let target = target(from: userInfo)
    else { return false }
    let session = AgentSession(
      id: target.session, host: target.host,
      rollup: ProgramStatusRollup(
        reporting: true, blocked: [], error: nil, working: false, done: nil, revision: 0,
        stale: false, blockedSince: nil))
    answerer.answer(
      AgentAnswer(
        heldID: target.heldID, decision: decision, label: "", isPrimary: false, detail: nil),
      for: session)
    return true
  }

  // MARK: Categories

  static func permissionCategoryObject() -> UNNotificationCategory {
    UNNotificationCategory(
      identifier: permissionCategory,
      actions: [
        UNNotificationAction(identifier: allowAction, title: "Allow", options: []),
        UNNotificationAction(identifier: denyAction, title: "Deny", options: []),
      ],
      intentIdentifiers: [])
  }

  /// A question's category: one action per option, titled with its label. None opens the app:
  /// answering is all an action does.
  static func questionCategoryObject(_ answer: NeedsYouAnswer) -> UNNotificationCategory? {
    guard case .question(let labels) = answer.offer else { return nil }
    return UNNotificationCategory(
      identifier: categoryIdentifier(answer),
      actions: labels.enumerated().map { index, label in
        UNNotificationAction(
          identifier: optionActionPrefix + String(index), title: label, options: [])
      },
      intentIdentifiers: [])
  }

  /// Registers the permission category, once at launch, before any banner posts.
  static func registerCategories(center: UNUserNotificationCenter = .current()) {
    center.setNotificationCategories([permissionCategoryObject()])
  }

  // MARK: Hosts

  static func encode(_ host: HostID) -> String {
    switch host {
    case .local: "local"
    case .remote(let id): id.uuidString
    }
  }

  static func decode(_ text: String) -> HostID? {
    if text == "local" { return .local }
    return UUID(uuidString: text).map(HostID.remote)
  }
}
