import Foundation

/// When an ended or past conversation was last active, as the Agents tab's Ended and Running
/// elsewhere rows word it in their time column (#772): relative while it is recent, then a fixed
/// day. Worked out when the row is drawn, never ticking: the rows are drawn again as the list is
/// read again, every 30 s while the tab is shown, which a minute's resolution needs.
enum AgentLastActive {
  /// "just now" under a minute, "5m ago" under an hour, "3h ago" under 12 hours (or earlier
  /// today), "Yesterday", the weekday ("Wed") within the last week, else the day ("26 Nov"), with
  /// its year when it isn't this year ("26 Nov 2025"). A time ahead of `now` (another clock) is
  /// "just now".
  static func words(
    _ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current
  ) -> String {
    let seconds = now.timeIntervalSince(date)
    if seconds < 60 { return "just now" }
    if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
    if seconds < 12 * 3600 || calendar.isDate(date, inSameDayAs: now) {
      return "\(Int(seconds / 3600))h ago"
    }
    let today = calendar.startOfDay(for: now)
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), date >= yesterday {
      return "Yesterday"
    }
    if let weekAgo = calendar.date(byAdding: .day, value: -6, to: today), date >= weekAgo {
      return format(date, template: "EEE", calendar: calendar, locale: locale)
    }
    let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
    return format(
      date, template: sameYear ? "dMMM" : "dMMMyyyy", calendar: calendar, locale: locale)
  }

  /// The full date and time, for the tooltip: "26 Nov 2026 at 14:05".
  static func full(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
  }

  private static func format(
    _ date: Date, template: String, calendar: Calendar, locale: Locale
  ) -> String {
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.locale = locale
    formatter.setLocalizedDateFormatFromTemplate(template)
    return formatter.string(from: date)
  }
}
