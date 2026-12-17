import DesignSystem
import SwiftUI

struct DashboardUsageRow: View {
  let footer: DashboardFooter?
  let loading: Bool

  var body: some View {
    if loading {
      Text("Reading CodexBar…")
    } else if let footer, !footer.groups.isEmpty {
      TimelineView(.periodic(from: .now, by: 60)) { context in
        ViewThatFits(in: .horizontal) {
          ForEach(CodingAgentUsageSegment.barWidths, id: \.self) { width in
            groups(footer, now: context.date, width: width).fixedSize()
          }
          ScrollView(.horizontal) {
            groups(footer, now: context.date, width: 24)
          }
        }
      }
    } else if footer?.partial == false {
      Text("Add accounts in CodexBar to see usage.")
    } else {
      Text("Couldn’t read usage from CodexBar.")
    }
  }

  private func groups(_ footer: DashboardFooter, now: Date, width: CGFloat) -> some View {
    HStack(spacing: 20) {
      ForEach(footer.groups) { group in
        HStack(spacing: 6) {
          switch group.id {
          case "claude": CodingAgentUsageSegment.logo(.claude)
          case "codex": CodingAgentUsageSegment.logo(.codex)
          default: Text(group.name).lineLimit(1).frame(maxWidth: 100)
          }
          ForEach(group.entries) { entry in
            DashboardMeter(
              group: group, entry: entry, showUsed: footer.showUsed,
              now: now, width: width)
          }
        }
      }
      if footer.partial {
        Image(systemName: "exclamationmark.triangle")
          .help("Some CodexBar readings are unavailable.")
          .accessibilityLabel("Some CodexBar readings are unavailable.")
      }
    }
  }
}

private struct DashboardMeter: View {
  let group: DashboardFooter.Group
  let entry: DashboardFooter.Entry
  let showUsed: Bool
  let now: Date
  let width: CGFloat
  @State private var open = false
  @Environment(\.themeTokens) private var tokens

  private var name: String {
    group.entries.count > 1 ? "\(group.name) \(entry.label)" : group.name
  }

  private func value(_ window: DashboardFooter.Window, at date: Date) -> String {
    guard let percentage = window.percentage(at: date) else {
      return window.idle ? "idle" : "reset"
    }
    return "\(Int(percentage.rounded()))% \(showUsed ? "used" : "remaining")"
  }

  private var spoken: String {
    var parts = ["\(name) quota"]
    if entry.failed { parts.append("Latest reading unavailable") }
    for window in entry.windows {
      let label =
        switch window.kind {
        case "session" where group.id == "codex" || group.id == "claude": "5h"
        case "weekly": "wk"
        default: window.title
        }
      parts.append("\(label) quota \(value(window, at: now))")
    }
    parts.append(entry.age(at: now))
    return parts.joined(separator: ". ")
  }

  var body: some View {
    Button {
      open.toggle()
    } label: {
      HStack(spacing: 6) {
        if group.entries.count > 1 {
          Text(entry.shortLabel)
        }
        if entry.failed {
          Image(systemName: "exclamationmark.circle").foregroundStyle(tokens.warning)
        }
        ForEach(entry.windows.prefix(2).indices, id: \.self) { index in
          bar(entry.windows[index], date: now, width: width, compact: true)
        }
      }
    }
    .buttonStyle(StatusBarSegmentButtonStyle())
    .help(spoken)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(spoken)
    .accessibilityIdentifier("terminal.statusBar.codingAgentUsage")
    .popover(isPresented: $open, arrowEdge: .bottom) {
      TimelineView(.periodic(from: now, by: 60)) { context in
        details(at: context.date)
      }
      .frame(width: CodingAgentUsageDetailView.popoverWidth)
      .lineLimit(nil)
    }
  }

  @ViewBuilder private func bar(
    _ window: DashboardFooter.Window, date: Date, width: CGFloat, compact: Bool
  ) -> some View {
    if let percentage = window.percentage(at: date) {
      let quota = window.quota
      let pace = quota?.sustainablePacePercentage(at: date) ?? 0
      let severity = quota?.pace(at: date).severity
      QuotaBar(
        usedPercentage: percentage, markerPercentage: showUsed ? pace : 100 - pace,
        fill: severity.map { QuotaBar.fill(for: $0, tokens) } ?? tokens.accent,
        width: width, compact: compact, showsMarker: quota != nil
      )
      .opacity(compact && entry.measuredAt == nil ? 0.5 : 1)
    } else if compact {
      Text("—").frame(width: width)
    }
  }

  private func details(at date: Date) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(name).font(.headline)
      if entry.failed {
        Label(
          "Latest reading unavailable. Check this account in CodexBar.",
          systemImage: "exclamationmark.circle"
        ).foregroundStyle(tokens.warning)
      }
      ForEach(entry.windows.indices, id: \.self) { index in
        let window = entry.windows[index]
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text("\(window.title) \(value(window, at: date))").fontWeight(.semibold)
            Spacer()
            if let reset = window.reset, reset > date {
              Text("Resets in \(reset, style: .relative)").font(.caption)
            }
          }
          if window.percentage(at: date) != nil {
            bar(
              window, date: date, width: CodingAgentUsageDetailView.popoverWidth - 28,
              compact: false)
            if let quota = window.quota {
              Text(quota.pace(at: date).accessibilityDescription).font(.caption)
            }
          } else if !window.idle {
            Text("Nothing read since the reset").font(.caption)
          }
        }
        .accessibilityElement(children: .combine)
      }
      Text(entry.age(at: date)).font(.caption).foregroundStyle(tokens.fgMuted)
    }
    .padding(14)
    .accessibilityIdentifier("terminal.statusBar.codingAgentUsage.detail")
  }
}
