import AppKit
import DaemonConnection
import Defaults
import Foundation

/// One request a program is waiting on the user for, as the Dock badge, the menu bar's list and
/// ⇧⌘M see it (#358).
struct WaitingRequest: Identifiable, Equatable {
  /// The attention episode: boot, session, record id and episode number.
  let id: String
  let session: UUID
  let record: ProgramStatusRecord
  let since: Date
  /// Its host's link is down: it may have been answered meanwhile.
  let stale: Bool
  /// Counted in the badge: alerts are on, and its program answered the probe, or the daemon saw
  /// it stay running, or Workroom alerted it (#481).
  let counted: Bool
}

/// Alerts for terminals that need the user, app-wide (#358). It hears every program-status change
/// from `ProgramStatusMonitor`, raises one alert per attention episode in the window the user last
/// used that terminal in, folds the program's own notification into it, and keeps the list of
/// waiting requests the badge and the menu bar count.
///
/// An episode is (daemon boot, session, record id, episode number): the daemon numbers each entry
/// into `blocked` from one counter per session, so a request that resolves and comes back is a new
/// episode, and a hand-off, which keeps `boot`, re-alerts nothing.
@MainActor
final class ProgramStatusAlerts: ObservableObject {
  static let shared = ProgramStatusAlerts()

  /// Every request waiting in a terminal attached in an open window, oldest first.
  @Published private(set) var waiting: [WaitingRequest] = []
  /// The sessions ⇧⌘M goes through, waiting longest first: `waiting`'s, and with Settings ▸ Labs ▸
  /// Agents on, every other session waiting on a host the app watches, which no tab shows (#760).
  @Published private(set) var waitingSessions: [UUID] = []

  var monitor: ProgramStatusMonitor = .shared
  /// Whether ⇧⌘M reaches sessions no tab shows: the Agents switch.
  var reachesSessionsWithNoTab: () -> Bool = { AgentsLab.shared.isOn }
  /// Opens a session's terminal however it can (`AgentsNavigator`), for one no tab shows.
  var openSession: (UUID) -> Bool = { AgentsNavigator.shared.open(sessionID: $0) }
  /// Every host whose terminals raise notifications: each window's and the Quick Terminal's.
  var notifyingHosts: () -> [any NotifyingHost] = { WindowRegistry.shared.notifyingHosts }
  var isEnabled: () -> Bool = { Defaults[.notifyWhenTerminalNeedsMe] }
  var isFinishEnabled: () -> Bool = { Defaults[.notifyWhenTurnFinishes] }
  var now: () -> Date = Date.init
  var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  /// Told when `waiting` changes, so the Dock badge and the menu bar follow (`WindowRegistry`).
  var onWaitingChange: (() -> Void)?

  private var listener: UUID?
  /// Episodes now waiting, by key.
  private var open: [String: Episode] = [:]
  private var notified: Set<String> = []
  /// Episodes Workroom has alerted, or will once a cooldown ends: only these absorb the program's own
  /// notification, so one that arrives for a request Workroom never raised is still shown.
  private var raised: Set<String> = []
  /// The last alert surfaced per terminal tab, for the rate limit.
  private var lastSurfaced: [TerminalTab.ID: (date: Date, episode: String)] = [:]
  private var deferred: [String: Task<Void, Never>] = [:]
  private var lastOSC: [UUID: (title: String, body: String?, date: Date)] = [:]
  /// A reporting program's own notification, waiting for the request it may announce (#481).
  private var held: [UUID: (body: String?, show: Show, task: Task<Void, Never>)] = [:]
  /// The program's own notification last shown per session, until a request's alert replaces it.
  private var shown: [UUID: (date: Date, body: String?, withdraw: () -> Void)] = [:]
  /// Sessions whose program finished its turn and has not started another: one alert per finish,
  /// and the program's own notification after it is dropped, whether finish alerts are on or not.
  private var finished: Set<UUID> = []
  /// Sessions whose finish was quiet because a background subagent will wake its agent, with when
  /// that finish changed: a finish that changed at another time is a new turn's, even with no
  /// `working` seen between them (a remote link down meanwhile), and alerts.
  private var quietFinish: [UUID: UInt64] = [:]

  /// Records and surfaces a program's own notification as an ordinary one, and returns how to
  /// withdraw it; nil when nothing was shown (its pane is the one being looked at).
  typealias Show = () -> (() -> Void)?

  func start() {
    guard listener == nil else { return }
    listener = monitor.addListener { [weak self] in self?.apply($0) }
  }

  static func episode(boot: String, session: UUID, record: ProgramStatusRecord) -> String {
    "\(boot)/\(session.uuidString.lowercased())/\(record.id)/\(record.episode)"
  }

  // MARK: Episodes

  /// One request a session waits on the user for, open now.
  private struct Episode {
    let session: UUID
    /// The `blockedSince` key of every record it has been (`ProgramStatusSession.blockedKey`): a
    /// blocked record's, and the held request's (#771) once one is held for it.
    var parts: Set<String>
    /// What it shows: the held request's record while one is held, else its blocked record.
    var record: ProgramStatusRecord
    var since: Date
  }

  /// A request `session` waits on now: a blocked record, the request its daemon holds (#771), or
  /// both, which are one request.
  private struct Request {
    /// The key it opens as when it is new: its blocked record's episode, else the held one's.
    let key: String
    let parts: Set<String>
    let record: ProgramStatusRecord
    let since: Date
  }

  /// `current`'s requests. With Settings ▸ Labs ▸ Agents on (`ProgramStatusMonitor.answers`), the
  /// request its daemon holds needs the user whatever its records say (Codex reports `working`
  /// while its hook holds, and its terminal shows nothing), and is folded into the newest blocked
  /// record when there is one: Claude Code reports `blocked` for the whole hold, and that is one
  /// request, not two. Off, only blocked records, as before.
  private func requests(of session: UUID, in current: ProgramStatusSession?) -> [Request] {
    guard let current else { return [] }
    let since = { current.blockedSince[ProgramStatusSession.blockedKey($0)] ?? .distantPast }
    let key = { Self.episode(boot: current.boot, session: session, record: $0) }
    var found: [Request] = []
    for record in current.records where record.state == .blocked {
      let part = ProgramStatusSession.blockedKey(record)
      guard !found.contains(where: { $0.parts.contains(part) }) else { continue }
      found.append(Request(key: key(record), parts: [part], record: record, since: since(record)))
    }
    guard monitor.answers, let held = current.heldRecord else { return found }
    let part = ProgramStatusSession.blockedKey(held)
    guard let newest = found.indices.max(by: { found[$0].since < found[$1].since }) else {
      return [Request(key: key(held), parts: [part], record: held, since: since(held))]
    }
    // Its answers name the held request, so it shows the held request's text.
    found[newest] = Request(
      key: found[newest].key, parts: found[newest].parts.union([part]), record: held,
      since: min(found[newest].since, since(held)))
    return found
  }

  func apply(_ change: ProgramStatusMonitor.Change) {
    for session in change.sessions {
      let current = monitor.sessions[session]
      // An open episode stays open while any record it has been still waits: a held request and
      // its blocked record can come and go in separate events, in either order, and one request
      // must never alert twice.
      var unclaimed = open.filter { $0.value.session == session }
      var keys: [(key: String, request: Request)] = []
      for request in requests(of: session, in: current) {
        let key =
          unclaimed.first { !$0.value.parts.isDisjoint(with: request.parts) }?.key ?? request.key
        unclaimed.removeValue(forKey: key)
        keys.append((key, request))
      }
      for key in unclaimed.keys { resolve(key) }
      for (key, request) in keys {
        let record = request.record
        if var episode = open[key] {
          episode.parts.formUnion(request.parts)
          episode.record = record
          episode.since = min(episode.since, request.since)
          open[key] = episode
        } else {
          open[key] = Episode(
            session: session, parts: request.parts, record: record, since: request.since)
          // There before the app was, or blocked while someone was looking at its terminal (the
          // rule a probed request gets from `alert`, for one the daemon promotes later): shown,
          // never alerted.
          if change.isLaunchSnapshot || attachments(of: session).contains(where: \.focused) {
            notified.insert(key)
          }
        }
        // A program that never probed alerts once the daemon has seen it stay running, or once
        // its own notification announced the request (#481).
        if !notified.contains(key), record.notify || held[session] != nil {
          let held = takeHeldEntry(session)
          // Workroom will not alert it (its terminal is being looked at): the program's own
          // notification is shown as before.
          if !alert(key, session: session, record: record, detail: held?.body), let held {
            showNow(session, body: held.body, held.show)
          }
        }
      }
      followFinish(session, current: current, isLaunchSnapshot: change.isLaunchSnapshot)
    }
    recomputeWaiting()
  }

  /// Alerts a program's finished turn once, when nobody is looking at its terminal. A finish that
  /// was there before the app was, or that the user watched, is only marked.
  private func followFinish(_ session: UUID, current: ProgramStatusSession?, isLaunchSnapshot: Bool)
  {
    guard let current else {
      forgetFinish(session)
      return
    }
    // A command result (#473) is the shell's, not a turn.
    let records = current.records.filter { $0.exitCode == nil }
    // Not reporting: the program has gone, so the next one's notifications are its own. A request
    // the daemon holds (#771) is a turn still going.
    if !current.reporting || open.values.contains(where: { $0.session == session })
      || records.contains(where: { $0.state == .working || $0.state == .blocked })
    {
      forgetFinish(session)
      return
    }
    // Only a program that answered the probe: a `printf` of a report never alerts.
    guard let done = records.last(where: { $0.state == .done && $0.notify }) else { return }
    if let quietAt = quietFinish[session], quietAt != done.changedAt { forgetFinish(session) }
    guard finished.insert(session).inserted, !isLaunchSnapshot else { return }
    // A turn that left a background subagent running is only marked: the subagent's end wakes
    // the agent with a turn of its own, and the turn that ends with none left alerts. Otherwise
    // each subagent's end alerts as the turn it wakes ends. A background shell alone alerts: a dev
    // server or a watcher may never end, and nothing would ever alert. A notification the program
    // wrote just before goes with the quiet finish, as with finish alerts off.
    if current.detail.backgroundWork.contains(where: { $0.kind == "subagent" }) {
      quietFinish[session] = done.changedAt
      _ = takeHeldEntry(session)
      return
    }
    // With finish alerts off, the finish says nothing: a notification its program wrote just
    // before it goes with it (#875).
    guard isFinishEnabled() else {
      _ = takeHeldEntry(session)
      return
    }
    let attachments = attachments(of: session)
    guard let destination = attachments.first, !attachments.contains(where: \.focused) else {
      return
    }
    // A program that wrote its own notification just before its finish report: this replaces it.
    let held = takeHeldEntry(session)
    destination.host.raiseFinished(
      targetID: destination.target, tabID: destination.tab, record: done, detail: held?.body)
  }

  /// The session's program is no longer at a finish: its next finish is a new one.
  private func forgetFinish(_ session: UUID) {
    finished.remove(session)
    quietFinish.removeValue(forKey: session)
  }

  /// A pane stopped showing `session` (Detached sessions › Active tab) while it still runs: once
  /// no pane shows it, its alerts go, since they would open a pane showing another session. The
  /// requests stay open, so a pane attaching to it again lists them as waiting.
  func paneLeft(session: UUID) {
    guard attachments(of: session).isEmpty else { return }
    for (key, entry) in open where entry.session == session {
      deferred.removeValue(forKey: key)?.cancel()
      for host in notifyingHosts() { host.withdrawNeedsYou(episode: key) }
    }
    recomputeWaiting()
  }

  /// A request left `blocked`: answered here or elsewhere, or its program ended.
  private func resolve(_ key: String) {
    open.removeValue(forKey: key)
    deferred.removeValue(forKey: key)?.cancel()
    for host in notifyingHosts() { host.withdrawNeedsYou(episode: key) }
  }

  /// `detail` is the program's own notification text, for a request whose report has no message.
  /// False when it will not alert: alerts are off, or someone is looking at the terminal.
  @discardableResult
  private func alert(
    _ key: String, session: UUID, record: ProgramStatusRecord, detail: String? = nil
  ) -> Bool {
    notified.insert(key)
    guard isEnabled() else { return false }
    let attachments = attachments(of: session)
    // Looking at it already, in any window: nothing to say.
    guard let destination = attachments.first, !attachments.contains(where: \.focused) else {
      return false
    }
    if let last = lastSurfaced[destination.tab], open[last.episode] != nil,
      now().timeIntervalSince(last.date) < ProgramStatusLimits.notifyCooldown.seconds
    {
      // The tab's previous request is still open and alerted moments ago: a program toggling its
      // state cannot flood the user. This one surfaces when the cooldown ends, if it still waits.
      let delay = ProgramStatusLimits.notifyCooldown.seconds - now().timeIntervalSince(last.date)
      raised.insert(key)
      deferred[key] = Task { [weak self] in
        try? await self?.sleep(.seconds(delay))
        guard let self, !Task.isCancelled else { return }
        self.deferred.removeValue(forKey: key)
        self.post(key, session: session, record: record, detail: detail)
      }
      return true
    }
    post(key, session: session, record: record, detail: detail)
    return true
  }

  private func post(
    _ key: String, session: UUID, record: ProgramStatusRecord, detail: String?
  ) {
    guard open[key] != nil, isEnabled() else { return }
    let attachments = attachments(of: session)
    guard let destination = attachments.first, !attachments.contains(where: \.focused) else {
      return
    }
    lastSurfaced[destination.tab] = (now(), key)
    raised.insert(key)
    var detail = detail
    // The program's own notification, shown moments ago because its request came late: the alert
    // replaces it rather than following it.
    if let earlier = shown.removeValue(forKey: session),
      now().timeIntervalSince(earlier.date) <= ProgramStatusLimits.notificationBackstop.seconds
    {
      earlier.withdraw()
      detail = detail ?? earlier.body
    }
    destination.host.raiseNeedsYou(
      targetID: destination.target, tabID: destination.tab, episode: key, record: record,
      detail: detail
    ) { [weak self] in self?.isStillWaiting(key, session: session) ?? false }
  }

  /// Right before a banner posts (after notification permission resolves): the request still waits,
  /// nobody is looking at its terminal, and alerts are still on.
  func isStillWaiting(_ key: String, session: UUID) -> Bool {
    open[key] != nil && isEnabled() && !attachments(of: session).contains(where: \.focused)
  }

  // MARK: The program's own notification

  /// A program's own notification (`.osc`) from a terminal of `session`: one request, one
  /// notification (#481). Dropped when another pane of the session raised the same one a moment
  /// ago; folded into its session's newest open request when Workroom has alerted it, whenever it
  /// comes (Claude Code's comes 6 s after its report), or raising it, with its text, when it has
  /// not alerted yet; held for `notificationHold` when the program reports but has no request yet
  /// (Codex writes its own just before its report); otherwise shown through `show`.
  func programNotified(session: UUID, title: String, body: String?, show: @escaping Show) {
    let date = now()
    if let last = lastOSC[session], last.title == title, last.body == body,
      date.timeIntervalSince(last.date) < ProgramStatusLimits.attachmentDedupe.seconds
    {
      return
    }
    lastOSC[session] = (title, body, date)
    // After a finished turn, the program's own notification (Claude Code's "waiting for your
    // input", a minute later) only says it again: Workroom alerted the finish, it was watched, or
    // finish alerts are off and the ✓ says it (#875).
    if finished.contains(session) { return }
    // With alerts off, the program's own notification is all the user gets, as before.
    guard isEnabled(), let current = monitor.sessions[session] else {
      return showNow(session, body: body, show)
    }
    let requests = open.filter { $0.value.session == session }
      .map { (key: $0.key, record: $0.value.record, since: $0.value.since) }
      .sorted { ($0.since, $0.key) > ($1.since, $1.key) }
    if let request = requests.first {
      if raised.contains(request.key) {
        for host in notifyingHosts() { host.mergeIntoNeedsYou(episode: request.key, body: body) }
      } else if notified.contains(request.key)
        || !alert(request.key, session: session, record: request.record, detail: body)
      {
        // A request Workroom does not alert (its terminal is being looked at): shown as before.
        showNow(session, body: body, show)
      }
      recomputeWaiting()
    } else if current.reporting {
      if let earlier = takeHeldEntry(session) { showNow(session, body: earlier.body, earlier.show) }
      let task = Task { [weak self] in
        try? await self?.sleep(ProgramStatusLimits.notificationHold)
        guard let self, !Task.isCancelled, let held = self.takeHeldEntry(session) else { return }
        self.showNow(session, body: held.body, held.show)
      }
      held[session] = (body, show, task)
    } else {
      showNow(session, body: body, show)
    }
  }

  private func showNow(_ session: UUID, body: String?, _ show: Show) {
    guard let withdraw = show() else { return }
    shown[session] = (now(), body, withdraw)
  }

  private func takeHeldEntry(_ session: UUID) -> (body: String?, show: Show)? {
    guard let entry = held.removeValue(forKey: session) else { return nil }
    entry.task.cancel()
    return (entry.body, entry.show)
  }

  // MARK: Waiting requests

  /// The attachments of `session` in open windows, the one the user focused last first.
  private func attachments(of session: UUID) -> [Attachment] {
    let found = notifyingHosts().flatMap { host in
      host.terminals.attachments(of: session).map {
        Attachment(host: host, target: $0.target, tab: $0.tab, focused: $0.focused)
      }
    }
    let recency = SwitcherRecency.shared.panes.ids
    return found.sorted {
      (recency.firstIndex(of: $0.tab) ?? .max) < (recency.firstIndex(of: $1.tab) ?? .max)
    }
  }

  private struct Attachment {
    let host: any NotifyingHost
    let target: TerminalTarget.ID
    let tab: TerminalTab.ID
    let focused: Bool
  }

  func recomputeWaiting() {
    let enabled = isEnabled()
    // `open` follows every change of the monitor's (`apply`), so it is what waits now.
    let all = open.compactMap { key, entry -> (request: WaitingRequest, shown: Bool)? in
      guard let session = monitor.sessions[entry.session] else { return nil }
      let request = WaitingRequest(
        id: key, session: entry.session, record: entry.record, since: entry.since,
        stale: monitor.hosts[session.host] == .stale,
        counted: (entry.record.notify || raised.contains(key)) && enabled)
      return (request, !attachments(of: entry.session).isEmpty)
    }
    .sorted { ($0.request.since, $0.request.id) < ($1.request.since, $1.request.id) }
    // The badge and the menu bar count only what an open tab shows, with Agents on or off.
    let next = all.filter(\.shown).map(\.request)
    let reachable = reachesSessionsWithNoTab() ? all.map(\.request) : next
    var sessions: [UUID] = []
    for request in reachable where !sessions.contains(request.session) {
      sessions.append(request.session)
    }
    if sessions != waitingSessions { waitingSessions = sessions }
    guard next != waiting else { return }
    waiting = next
    onWaitingChange?()
  }

  /// How many waiting requests the badge counts.
  var countedWaiting: Int { waiting.count { $0.counted } }

  /// Where `request` is shown: "Terminal 2 in fix-auth", in the window it was last focused in.
  func place(of request: WaitingRequest) -> String? {
    guard let destination = attachments(of: request.session).first else { return nil }
    return destination.host.terminalPlace(targetID: destination.target, tabID: destination.tab)
  }

  /// Opens the terminal `request` waits in, raising its window.
  func open(_ request: WaitingRequest) {
    guard let destination = attachments(of: request.session).first else { return }
    WindowRegistry.shared.open(targetID: destination.target, tabID: destination.tab, notifID: nil)
  }

  // MARK: ⇧⌘M

  /// Go to the terminal that has waited longest; from a waiting terminal, to the next one, wrapping.
  /// With Agents on (#760) that includes a session no tab shows, which opens as a new tab
  /// (`AgentsNavigator`). Returns false (the caller beeps) when there is nowhere else to go.
  @discardableResult
  func goToNextWaiting(from keyHost: (any NotifyingHost)?) -> Bool {
    guard let next = Self.next(after: keyHost?.focusedTerminalSession, in: waitingSessions)
    else { return false }
    guard let destination = attachments(of: next).first else {
      return reachesSessionsWithNoTab() && openSession(next)
    }
    WindowRegistry.shared.open(targetID: destination.target, tabID: destination.tab, notifID: nil)
    return true
  }

  /// The waiting session after `current` in `ordered` (oldest first), wrapping; the oldest when
  /// `current` is not waiting; nil when there is nothing else to go to.
  static func next(after current: UUID?, in ordered: [UUID]) -> UUID? {
    guard let current, let index = ordered.firstIndex(of: current) else { return ordered.first }
    let next = ordered[(index + 1) % ordered.count]
    return next == current ? nil : next
  }
}

extension Duration {
  fileprivate var seconds: TimeInterval {
    TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
  }
}
