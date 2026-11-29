import Foundation
import UserNotifications

/// Bridges `WorkroomNotification`s to native macOS notifications. Behind a protocol so the
/// posting decision can be exercised with a spy in tests (mirrors `CommandRunning`).
///
/// One delivered notification per tab — the request identifier IS the tab id — so repeated
/// activity in the same terminal REPLACES the banner instead of stacking. `userInfo` carries the
/// ids a click needs to route back to the terminal (consumed in `AppDelegate`).
protocol SystemNotifying: Sendable {
  /// Request authorization lazily, the first time we'd actually post (a cold launch prompt
  /// hurts grant rate — issue #10 review, tension 3). Returns whether posting is permitted.
  func ensureAuthorized() async -> Bool
  func post(_ notification: WorkroomNotification)
  func withdraw(tabIDs: [TerminalTab.ID])
  /// Withdraw delivered banners by request identifier (a "needs you" alert's is its episode).
  func withdraw(identifiers: [String])
}

extension SystemNotifying {
  func withdraw(identifiers: [String]) {}
}

struct SystemNotifier: SystemNotifying {
  /// Pure mapping from a notification to its request fields, so identity + `userInfo` is
  /// testable without `UNUserNotificationCenter`.
  struct Payload: Equatable {
    let identifier: String
    let title: String
    let subtitle: String?
    let body: String?
    let userInfo: [String: String]
    /// A "needs you" banner that can answer its request: its actions' category (#771).
    var categoryIdentifier: String? = nil
  }

  static func payload(for n: WorkroomNotification) -> Payload {
    let body: String?
    if n.count > 1 {
      body = [n.body, "(\(n.count))"].compactMap { $0 }.joined(separator: " ")
    } else {
      body = n.body
    }
    var userInfo = [
      "targetID": n.targetID.encoded, "tabID": n.tabID.uuidString, "notifID": n.id.uuidString,
    ]
    if let answer = n.answer {
      userInfo.merge(NeedsYouActions.userInfo(answer)) { _, new in new }
    }
    return Payload(
      // A "needs you" alert is one banner per request (#358), so resolving one withdraws only it.
      identifier: n.episode ?? n.tabID.uuidString,
      title: n.title,
      subtitle: n.source.isEmpty ? nil : n.source,
      body: body,
      userInfo: userInfo,
      categoryIdentifier: n.answer.map(NeedsYouActions.categoryIdentifier))
  }

  func ensureAuthorized() async -> Bool {
    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    switch settings.authorizationStatus {
    case .authorized, .provisional:
      return true
    case .notDetermined:
      return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    default:
      return false
    }
  }

  func post(_ notification: WorkroomNotification) {
    let p = Self.payload(for: notification)
    let content = UNMutableNotificationContent()
    content.title = p.title
    if let subtitle = p.subtitle { content.subtitle = subtitle }
    if let body = p.body { content.body = body }
    content.userInfo = p.userInfo
    content.sound = .default
    if let category = p.categoryIdentifier { content.categoryIdentifier = category }
    let request = UNNotificationRequest(identifier: p.identifier, content: content, trigger: nil)
    let center = UNUserNotificationCenter.current()
    // A question's options are its own category's actions: registered beside the others before
    // its banner posts, keeping the newest few so the set never grows without end.
    guard let answer = notification.answer,
      let category = NeedsYouActions.questionCategoryObject(answer)
    else {
      center.add(request)
      return
    }
    center.getNotificationCategories { existing in
      let questions = existing.filter {
        $0.identifier.hasPrefix(NeedsYouActions.questionCategoryPrefix)
          && $0.identifier != category.identifier
      }
      let kept = existing.filter {
        !$0.identifier.hasPrefix(NeedsYouActions.questionCategoryPrefix)
      }
      var all = kept.union(questions.prefix(Self.keptQuestionCategories))
      all.insert(category)
      all.insert(NeedsYouActions.permissionCategoryObject())
      center.setNotificationCategories(all)
      center.add(request)
    }
  }

  /// How many earlier questions' categories stay registered: their banners may still be up.
  static let keptQuestionCategories = 15

  func withdraw(tabIDs: [TerminalTab.ID]) {
    withdraw(identifiers: tabIDs.map(\.uuidString))
  }

  func withdraw(identifiers ids: [String]) {
    let center = UNUserNotificationCenter.current()
    center.removeDeliveredNotifications(withIdentifiers: ids)
    center.removePendingNotificationRequests(withIdentifiers: ids)
  }
}
