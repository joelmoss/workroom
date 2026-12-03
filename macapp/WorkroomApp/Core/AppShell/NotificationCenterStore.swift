import Foundation

/// A notification-worthy signal a terminal emitted. Detection is explicit-only: the program (or
/// shell) asks for attention via an OSC notification escape sequence, which libghostty parses and
/// surfaces as a desktop-notification action. Plain output — and the bare bell — are deliberately
/// NOT recorded here: the bell rings the system beep via GhosttyRuntimeAdapter's RING_BELL handler
/// but is intentionally not logged as a notification (plan C1 — it's a content-free signal).
enum TerminalActivity: Equatable {
  case osc(title: String, body: String?)
}

/// One entry in the in-memory notification history. Named `WorkroomNotification` (not
/// `Notification`) to avoid clashing with `Foundation.Notification`. Identity for routing a
/// click back to a live terminal is `(targetID, tabID)`; both are session-scoped (tab ids are
/// per-launch UUIDs), so history is intentionally session-only — see `NotificationCenterStore`.
struct WorkroomNotification: Identifiable, Equatable {
  let id: UUID
  /// Changes only when its pane moves to another workroom (`repoint(tab:)`).
  var targetID: TerminalTarget.ID
  let tabID: TerminalTab.ID
  /// Human-readable origin captured at record time — the project name (and workroom, for a
  /// workroom terminal), e.g. "platform" or "platform / fix-auth". Shown in the panel + banner.
  let source: String
  var title: String
  var body: String?
  var date: Date
  /// Number of coalesced events this entry represents (OSC entries stay distinct, so it's always
  /// 1 today; retained for the panel's ×N display).
  var count: Int
  /// For a "needs you" alert (#358), the attention episode it raised (`ProgramStatusAlerts`). The
  /// request it names is counted in the badge while it waits, read or not, so the entry itself is
  /// left out of `unreadExcludingRequests`.
  var episode: String? = nil
  /// The window that raised it (its store), so closing that window drops it (ADR 0064, #573 D3).
  /// A workroom moving to another window takes its notifications along (`repoint`).
  var origin: ObjectIdentifier? = nil
  /// For a "needs you" alert whose request Workroom can answer (#771): what its banner's actions
  /// answer, set as the banner posts.
  var answer: NeedsYouAnswer? = nil
  /// Its title already names its terminal and workroom ("Terminal 2 in fix-auth finished", a
  /// program's own notification since #875), so `source` keeps only what the title leaves out.
  var titleNamesPlace = false
}

/// The notification spine: an in-memory, session-only history that drives every surface
/// (system banner, sidebar/tab/toolbar badges, the inspector panel). Owned by `AppStore`
/// (`let notifications = NotificationCenterStore()`), mirroring `let terminals = TerminalPanes()`.
///
/// There is no read state: a notification lives until it's dismissed — the user focuses or opens
/// its terminal, clicks it in the panel, or clears the panel — or until it's evicted at the cap.
/// Nothing lingers once seen. Counts are derived together from `items` (capped at 500), cached until
/// it changes, rather than maintained as incremental tallies, so a badge can't drift. Sidebar
/// redraws read many badges: scanning the same 500 entries for every row was costly (#534).
///
/// ```
///   record(target,tab,activity, focused) ─▶ focused? drop
///                                          ─▶ osc:  append a distinct item
///                                          ─▶ trim to 500 (drop oldest)
///   count(tab|target) / total          = shared derived summary, invalidated on every items change
///   dismiss(...) / removeForTarget     = filter the matching items out
/// ```
@MainActor
final class NotificationCenterStore: ObservableObject {
  @Published private(set) var items: [WorkroomNotification] = [] {
    didSet {
      cachedCounts = nil
      onTotalChange?(total)
    }
  }

  private struct Counts {
    var byTab: [TerminalTab.ID: Int] = [:]
    var byTarget: [TerminalTarget.ID: Int] = [:]
    var total = 0
    var excludingRequests = 0

    init(_ items: [WorkroomNotification]) {
      for item in items {
        byTab[item.tabID, default: 0] += item.count
        byTarget[item.targetID, default: 0] += item.count
        total += item.count
        if item.episode == nil { excludingRequests += item.count }
      }
    }
  }

  private var cachedCounts: Counts?
  private var counts: Counts {
    if let cachedCounts { return cachedCounts }
    let fresh = Counts(items)
    cachedCounts = fresh
    return fresh
  }

  /// Fired with the new aggregate `total` whenever the history changes, so a coordinator can mirror
  /// the count onto an AppKit surface (the Dock icon badge) WITHOUT coupling this store to AppKit —
  /// the same seam as `TerminalPanes.Event.activity`. Driving the Dock badge from here (the
  /// model), not a SwiftUI view, is deliberate: SwiftUI suspends a hidden/occluded window's body
  /// updates — exactly when a backgrounded terminal posts a notification and the badge must change —
  /// so a view-driven `.onChange` misses it until the app is next foregrounded (issue #32).
  var onTotalChange: ((Int) -> Void)?

  /// Bounds memory and keeps the panel list snappy under a chatty emitter (decision 4.1).
  private let cap: Int
  /// Injectable clock so coalescing/ordering is unit-testable (mirrors `BranchResolver`'s runner).
  private let now: () -> Date

  init(cap: Int = 500, now: @escaping () -> Date = Date.init) {
    self.cap = cap
    self.now = now
  }

  // MARK: Recording

  /// Record an activity event. Returns the resulting entry when something was recorded (so the
  /// caller can decide whether to also post a system banner), or `nil` when the event was
  /// dropped because the user is already looking at that terminal.
  @discardableResult
  func record(
    targetID: TerminalTarget.ID, tabID: TerminalTab.ID, source: String = "",
    activity: TerminalActivity, focused: Bool, origin: ObjectIdentifier? = nil,
    titleNamesPlace: Bool = false
  ) -> WorkroomNotification? {
    guard !focused else { return nil }
    guard case .osc(let title, let body) = activity else { return nil }
    // OSC notifications carry a real message — keep each one distinct in the history. The title is
    // stored verbatim (empty allowed); the panel leads with the body when there's no title rather
    // than showing a placeholder.
    return append(
      WorkroomNotification(
        id: UUID(), targetID: targetID, tabID: tabID, source: source,
        title: title, body: body, date: now(), count: 1, origin: origin,
        titleNamesPlace: titleNamesPlace))
  }

  /// Record a notice from the app itself, about `targetID` rather than one of its terminals. Its tab
  /// id names no tab, so focusing a terminal never dismisses it unread: only opening or clearing it
  /// does. Never dropped, because the app raises one only when the user must hear it.
  @discardableResult
  func recordNotice(
    targetID: TerminalTarget.ID, source: String, title: String, body: String?,
    origin: ObjectIdentifier? = nil
  ) -> WorkroomNotification {
    append(
      WorkroomNotification(
        id: UUID(), targetID: targetID, tabID: UUID(), source: source,
        title: title, body: body, date: now(), count: 1, origin: origin))
  }

  /// Record a "needs you" alert for a request a program in `tabID` waits on (#358). Never dropped
  /// for focus here: `ProgramStatusAlerts` raises one only when no attachment of the session has it.
  @discardableResult
  func recordNeedsYou(
    targetID: TerminalTarget.ID, tabID: TerminalTab.ID, source: String, title: String,
    body: String?, episode: String, origin: ObjectIdentifier? = nil
  ) -> WorkroomNotification {
    append(
      WorkroomNotification(
        id: UUID(), targetID: targetID, tabID: tabID, source: source,
        title: title, body: body, date: now(), count: 1, episode: episode, origin: origin))
  }

  /// The program's own notification about a request already raised: folded into its entry, with
  /// the program's text only where the entry had none. Returns whether an entry was here.
  @discardableResult
  func merge(episode: String, body: String?) -> Bool {
    guard let index = items.firstIndex(where: { $0.episode == episode }) else { return false }
    if items[index].body?.isEmpty ?? true, let body, !body.isEmpty { items[index].body = body }
    return true
  }

  /// The request was answered or its program ended: its alert goes. Returns the tabs it was on.
  @discardableResult
  func dismiss(episode: String) -> [TerminalTab.ID] {
    let tabs = items.filter { $0.episode == episode }.map(\.tabID)
    if !tabs.isEmpty { items.removeAll { $0.episode == episode } }
    return tabs
  }

  @discardableResult
  private func append(_ n: WorkroomNotification) -> WorkroomNotification {
    items.append(n)
    if items.count > cap {
      items.removeFirst(items.count - cap)
    }
    return n
  }

  // MARK: Derived counts (rebuilt from items — no incremental state to drift)

  func count(tab: TerminalTab.ID) -> Int {
    counts.byTab[tab, default: 0]
  }

  func count(target: TerminalTarget.ID) -> Int {
    counts.byTarget[target, default: 0]
  }

  var total: Int {
    counts.total
  }

  /// Unread notifications other than "needs you" alerts, whose requests are counted by
  /// `ProgramStatusAlerts` while they wait, however the alert itself was read (#358).
  var unreadExcludingRequests: Int {
    counts.excludingRequests
  }

  // MARK: Mutations

  /// Dismiss (delete) a notification once it's been seen — there is no read state to leave behind,
  /// so reading is removal. Dismissing by tab clears everything that terminal accrued.
  func dismiss(notifID: UUID) { items.removeAll { $0.id == notifID } }
  func dismiss(tab: TerminalTab.ID) { items.removeAll { $0.tabID == tab } }

  /// Drop a deleted target's items (so a removed workroom's badges/history disappear). Returns
  /// the affected tab ids so the caller can also withdraw any delivered system banners.
  @discardableResult
  func removeForTarget(_ target: TerminalTarget.ID) -> [TerminalTab.ID] {
    let dropped = Set(items.filter { $0.targetID == target }.map(\.tabID))
    items.removeAll { $0.targetID == target }
    return Array(dropped)
  }

  func clear() { items.removeAll() }

  /// Dismiss what opening a terminal settles: the one notification opened, else all of its tab's.
  func dismiss(notifID: UUID?, orTab tabID: TerminalTab.ID?) {
    if let notifID { dismiss(notifID: notifID) } else if let tabID { dismiss(tab: tabID) }
  }

  /// Drop everything `origin` raised, as its window closes (#573 D3). Returns what went, for its
  /// banners.
  func removeAll(from origin: ObjectIdentifier) -> [WorkroomNotification] {
    let dropped = items.filter { $0.origin == origin }
    if !dropped.isEmpty { items.removeAll { $0.origin == origin } }
    return dropped
  }

  /// The notifications `source` raised for `target` now belong to `destination`, the window its
  /// workroom moved to. Another window showing the same workroom keeps its own.
  func repoint(
    target: TerminalTarget.ID, from source: ObjectIdentifier, to destination: ObjectIdentifier
  ) {
    for index in items.indices
    where items[index].targetID == target && items[index].origin == source {
      items[index].origin = destination
    }
  }

  /// `tab`'s notifications now belong to `target` in the window `destination`: its pane moved
  /// there from the Quick Terminal, so a click finds it in its new place.
  func repoint(tab: TerminalTab.ID, to target: TerminalTarget.ID, in destination: ObjectIdentifier)
  {
    for index in items.indices where items[index].tabID == tab {
      items[index].targetID = target
      items[index].origin = destination
    }
  }

  /// The kinds of notification a tab keeps only its newest of.
  enum Latest: Hashable {
    /// Workroom's "finished" alert, which the tab's next finish replaces.
    case finish
    /// The program's own notification, which its next one replaces (#875).
    case programNotification
  }

  /// Each tab's newest notification of each `Latest` kind.
  private var latest: [Latest: [TerminalTab.ID: UUID]] = [:]

  /// Make `notif` the newest `kind` of `tab`, returning the one it replaces.
  func replaceLatest(_ kind: Latest, of tab: TerminalTab.ID, with notif: UUID) -> UUID? {
    latest[kind, default: [:]].updateValue(notif, forKey: tab)
  }

  // MARK: Test seam

  /// Replace the history wholesale with a fixed set — the UI-test fixture (`UITestFixture`) and unit
  /// tests only. The production path is `record`, which stamps `now()` and drops focused events; this
  /// exists so a test can populate the panel with the back-dated, multi-line, and coalesced (×N)
  /// entries that `record` can't synthesise. Inert unless called (only fixture mode / tests do).
  func seedForTesting(_ seed: [WorkroomNotification]) { items = seed }
}

/// Pure gates for how a recorded event should surface, split by app activation so the rules are
/// unit-testable without `NSApp` (decision 1.2). The two are mutually exclusive for a recorded
/// event: backgrounded ⇒ native banner; foregrounded ⇒ in-app (toast or sidebar flash) + sound.
enum NotificationGate {
  /// Raise a native banner only when the app is NOT frontmost (in-app surfaces carry the
  /// foreground case).
  static func shouldPostBanner(recorded: Bool, appActive: Bool) -> Bool {
    recorded && !appActive
  }

  /// Present the event in-app (toast/flash + sound) only while the app IS frontmost — the
  /// foreground counterpart of `shouldPostBanner` (issue #31).
  static func shouldPresentInApp(recorded: Bool, appActive: Bool) -> Bool {
    recorded && appActive
  }
}
