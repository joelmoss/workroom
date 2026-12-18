import DesignSystem
import SwiftUI

struct DashboardUsageRow: View {
  let footer: DashboardFooter?
  let loading: Bool
  var focusedID: DashboardFooter.Entry.ID?

  var body: some View {
    if let footer, !footer.groups.isEmpty {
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
    } else if loading {
      Text("Checking usage…").foregroundStyle(.secondary)
    } else if footer?.partial == false {
      Text("Add accounts in CodexBar to see usage.")
    } else {
      Text("Couldn’t read usage from CodexBar.")
    }
  }

  private func groups(_ footer: DashboardFooter, now: Date, width: CGFloat) -> some View {
    HStack(spacing: Spacing.xxl) {
      ForEach(footer.groups) { group in
        HStack(spacing: Spacing.s) {
          switch group.id {
          case "claude": CodingAgentUsageSegment.logo(.claude)
          case "codex": CodingAgentUsageSegment.logo(.codex)
          default: Text(group.name).lineLimit(1).frame(maxWidth: 100)
          }
          ForEach(group.entries) { entry in
            DashboardMeter(
              group: group, entry: entry, showUsed: footer.showUsed,
              now: now, width: width, loading: loading, highlighted: entry.id == focusedID)
          }
        }
      }
      if footer.partial {
        WarningGlyph()
          .help("Some CodexBar readings are unavailable.")
          .accessibilityLabel("Some CodexBar readings are unavailable.")
      }
    }
  }
}

struct DashboardMeter: View {
  let group: DashboardFooter.Group
  let entry: DashboardFooter.Entry
  let showUsed: Bool
  let now: Date
  let width: CGFloat
  let loading: Bool
  var highlighted = false
  var inPane = false
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  @State private var open = false
  @Environment(\.themeTokens) private var tokens

  private var name: String {
    group.entries.count > 1 ? "\(group.name) \(entry.label)" : group.name
  }

  private var spoken: String {
    var parts = ["\(name) quota"]
    if highlighted { parts.append("Focused pane") }
    if loading { parts.append("Checking usage…") }
    if let warning = entry.warning(at: now) { parts.append(warning) }
    if let warning = entry.providerWarning { parts.append(warning) }
    for window in entry.windows {
      parts.append("\(window.spokenLabel) quota \(window.valueText(at: now, showUsed: showUsed))")
    }
    parts.append(entry.age(at: now))
    return parts.joined(separator: ". ")
  }

  var body: some View {
    Button {
      open.toggle()
    } label: {
      HStack(spacing: Spacing.s) {
        if group.entries.count > 1 {
          Text(entry.shortLabel)
        }
        if entry.warning(at: now) != nil || entry.providerWarning != nil {
          Image(systemName: "exclamationmark.circle").foregroundStyle(tokens.warning)
        }
        ForEach(entry.windows.prefix(2).indices, id: \.self) { index in
          DashboardQuotaBar(
            window: entry.windows[index], now: now, showUsed: showUsed, width: width, compact: true
          ).opacity(entry.dimmed(at: now) ? 0.5 : 1)
        }
      }
    }
    .buttonStyle(StatusBarSegmentButtonStyle())
    .background {
      if highlighted {
        RoundedRectangle(cornerRadius: 4)
          .strokeBorder(tokens.accent, lineWidth: 1)
          .padding(-3)
      }
    }
    .help(spoken)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(spoken)
    .accessibilityIdentifier(inPane ? "dashboard.paneMeter" : "terminal.statusBar.codingAgentUsage")
    .popover(isPresented: $open, arrowEdge: .bottom) {
      DashboardAccountDetails(
        name: name, entry: entry, showUsed: showUsed, loading: loading,
        actions: usage.dashboardDetailActions)
    }
  }
}

struct DashboardQuotaBar: View {
  let window: DashboardFooter.Window
  let now: Date
  let showUsed: Bool
  let width: CGFloat
  let compact: Bool
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    if let percentage = window.percentage(at: now) {
      let quota = window.quota
      let pace = quota?.sustainablePacePercentage(at: now) ?? 0
      let severity = quota?.pace(at: now).severity
      QuotaBar(
        usedPercentage: percentage, markerPercentage: showUsed ? pace : 100 - pace,
        fill: severity.map { QuotaBar.fill(for: $0, tokens) } ?? tokens.accent,
        width: width, compact: compact, showsMarker: quota != nil
      )
    } else if compact {
      Text("—").frame(width: width)
    }
  }

}
