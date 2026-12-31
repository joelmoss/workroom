import DesignSystem
import SwiftUI

extension DashboardFooter.Entry {
  fileprivate func meterWarning(at now: Date) -> String? { warning(at: now) ?? providerWarning }
}

struct DashboardMeterPresentation {
  let now: Date
  let showUsed: Bool
  let loading: Bool

  func spoken(_ entry: DashboardFooter.Entry, in group: DashboardFooter.Group) -> String {
    group.spoken(entry, now: now, showUsed: showUsed, loading: loading)
  }
}

struct DashboardUsageRow: View {
  let footer: DashboardFooter?
  let loading: Bool
  @EnvironmentObject private var usage: CodingAgentUsageMonitor

  var body: some View {
    if let footer, !footer.groups.isEmpty {
      TimelineView(.periodic(from: .now, by: 60)) { context in
        let count = footer.groups.reduce(0) { $0 + $1.entries.count }
        // Widest first. Which bar is which window isn't drawn: the tooltip and popover name them.
        let widths: [CGFloat] = [44, 32, 24]
        ViewThatFits(in: .horizontal) {
          ForEach(widths, id: \.self) { width in
            groups(footer, showing: count, now: context.date, width: width)
          }
          if let narrowest = widths.last {
            ForEach((0..<count).reversed(), id: \.self) { shown in
              groups(footer, showing: shown, now: context.date, width: narrowest)
            }
          }
        }
      }
    } else if loading {
      Text("Checking usage…").foregroundStyle(.secondary)
    } else if footer?.partial == false {
      Text("Add accounts in CodexBar to see usage.")
    } else {
      Text(usage.dashboardDiagnostics.guidance ?? "Couldn’t read usage from CodexBar.")
        .lineLimit(1)
    }
  }

  private func groups(
    _ footer: DashboardFooter, showing count: Int, now: Date, width: CGFloat
  ) -> some View {
    let layout = footer.layout(showing: count)
    let presentation = DashboardMeterPresentation(
      now: now, showUsed: footer.showUsed, loading: loading)
    return HStack(spacing: Spacing.xxl) {
      ForEach(layout.inline) { section in
        let group = section.group
        HStack(spacing: Spacing.s) {
          switch group.id {
          case "claude": CodingAgentLogo(backend: .claude)
          case "codex": CodingAgentLogo(backend: .codex)
          default: Text(group.name).lineLimit(1).frame(maxWidth: 100)
          }
          ForEach(section.entries) { entry in
            DashboardMeter(group: group, entry: entry, presentation: presentation, width: width)
          }
        }
      }
      if !layout.overflow.isEmpty {
        DashboardOverflow(layout: layout, presentation: presentation)
      }
      if footer.partial {
        let message = footer.recovery ?? "Some CodexBar readings are unavailable."
        WarningGlyph()
          .help(message)
          .accessibilityLabel(message)
      }
    }
    .fixedSize()
  }
}

private struct DashboardOverflow: View {
  let layout: DashboardFooter.Layout
  let presentation: DashboardMeterPresentation
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  @State private var selectedID: DashboardFooter.Entry.ID?

  private var selected: Binding<DashboardFooter.Entry?> {
    Binding {
      guard let selectedID else { return nil }
      return layout.overflow.first { $0.id == selectedID.provider }?
        .entries.first { $0.id == selectedID }
    } set: {
      selectedID = $0?.id
    }
  }

  var body: some View {
    let count = layout.overflowCount
    let label = count == 1 ? "1 more account" : "\(count) more accounts"
    Menu {
      ForEach(layout.overflow) { section in
        let group = section.group
        Section(group.name) {
          ForEach(section.entries) { entry in
            let spoken = presentation.spoken(entry, in: group)
            Button(title(for: entry, in: group)) { selectedID = entry.id }
              .help(spoken)
              .accessibilityLabel(spoken)
          }
        }
      }
    } label: {
      Text("+\(count)")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help(label)
    .accessibilityLabel(label)
    .accessibilityIdentifier("terminal.statusBar.codingAgentUsage.more")
    .popover(item: selected, arrowEdge: .bottom) { entry in
      if let section = layout.overflow.first(where: { $0.id == entry.id.provider }) {
        DashboardAccountDetails(
          name: section.group.name(for: entry), entry: entry, showUsed: presentation.showUsed,
          loading: presentation.loading, actions: usage.dashboardDetailActions)
      }
    }
  }

  private func title(for entry: DashboardFooter.Entry, in group: DashboardFooter.Group) -> String {
    var parts = [group.name(for: entry)]
    if entry.meterWarning(at: presentation.now) != nil { parts.append("⚠︎") }
    for window in entry.windows.prefix(2) {
      let value = window.valueText(at: presentation.now, showUsed: presentation.showUsed)
      parts.append("\(window.spokenLabel) \(value)")
    }
    return parts.joined(separator: " · ")
  }
}

struct DashboardMeter: View {
  let group: DashboardFooter.Group
  let entry: DashboardFooter.Entry
  let presentation: DashboardMeterPresentation
  let width: CGFloat
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  @State private var open = false
  @FocusState private var focused: Bool
  /// Bound to a view that never takes focus. When a pane takes focus as it is inserted into the
  /// window's `NavigationSplitView` (the creation checklist), SwiftUI reads the meters' Bool focus
  /// bindings as true, this one and `focused` alike. Only `focused` is true when the keyboard is on
  /// this meter.
  @FocusState private var focusedElsewhere: Bool
  @Environment(\.themeTokens) private var tokens
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    let spoken = presentation.spoken(entry, in: group)
    let now = presentation.now
    let showUsed = presentation.showUsed
    Button {
      open.toggle()
    } label: {
      HStack(spacing: Spacing.s) {
        if group.entries.count > 1 {
          Text(entry.shortLabel).foregroundStyle(tokens.fg)
        }
        if let warning = entry.meterWarning(at: now) {
          WarningGlyph().help(warning)
        }
        ForEach(entry.windows.prefix(2).indices, id: \.self) { index in
          DashboardQuotaBar(
            window: entry.windows[index], now: now, showUsed: showUsed, width: width, compact: true
          ).opacity(entry.dimmed(at: now) && contrast != .increased ? 0.5 : 1)
        }
      }
    }
    .buttonStyle(StatusBarSegmentButtonStyle())
    .focused($focused)
    .focusEffectDisabled()
    .background { Color.clear.focused($focusedElsewhere) }
    .overlay {
      if focused, !focusedElsewhere {
        RoundedRectangle(cornerRadius: Radius.xs)
          .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
          .padding(-3)
          .allowsHitTesting(false)
      }
    }
    .help(spoken)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(spoken)
    .accessibilityIdentifier("terminal.statusBar.codingAgentUsage")
    .popover(isPresented: $open, arrowEdge: .bottom) {
      DashboardAccountDetails(
        name: group.name(for: entry), entry: entry, showUsed: showUsed,
        loading: presentation.loading,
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
