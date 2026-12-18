import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain

extension DashboardPaneLinks: Defaults.Serializable {}

extension Defaults.Keys {
  static let dashboardPaneLinks = Key<DashboardPaneLinks>(
    "dashboardPaneLinks", default: DashboardPaneLinks(), suite: .app)
}

/// Observe selection in the window that owns the footer. Changing focus never changes the
/// monitor's snapshot or another window's highlight, even when the pane footer is turned off.
struct DashboardWindowUsage: View {
  let footer: DashboardFooter?
  let loading: Bool
  @EnvironmentObject private var store: AppStore
  @Default(.dashboardPaneLinks) private var links

  var body: some View {
    let visible = footer.map(DashboardWindowStore.shared.preferences.window)
    // Hiding every account is a valid choice, not an empty CodexBar inventory.
    if visible?.groups.isEmpty != true || footer?.groups.isEmpty == true {
      DashboardUsageRow(footer: visible, loading: loading, focusedID: focusedID)
    }
  }

  private var focusedID: DashboardFooter.Entry.ID? {
    guard let footer, let target = store.selectedTarget,
      let tab = store.terminals.focusedTab(for: target),
      !store.terminals.detachedTabIDs.contains(tab.id),
      let profile = TerminalStatusBarModel.Usage.running(in: tab.terminal, target: target)?
        .dashboardProfile
    else { return nil }
    return links.meter(for: profile, in: footer)?.entry.id
  }
}

struct DashboardPaneUsage: View {
  let profile: DashboardProfile
  /// Keep the full provider group for label counts, including accounts hidden in the window.
  let footer: DashboardFooter
  @EnvironmentObject private var usage: CodingAgentUsageMonitor
  @Default(.dashboardPaneLinks) private var links
  @State private var choosing = false

  var body: some View {
    if let meter = links.meter(for: profile, in: footer) {
      TimelineView(.periodic(from: .now, by: 60)) { context in
        let presentation = DashboardMeterPresentation(
          now: context.date, showUsed: footer.showUsed, loading: usage.isPolling)
        ViewThatFits(in: .horizontal) {
          ForEach(CodingAgentUsageSegment.barWidths, id: \.self) { width in
            HStack(spacing: Spacing.s) {
              CodingAgentUsageSegment.logo(profile.backend)
              DashboardMeter(
                group: meter.group, entry: meter.entry, presentation: presentation, width: width,
                inPane: true)
            }.fixedSize()
          }
          Color.clear.frame(width: 0, height: 0)
        }
      }
    } else if !links.isIgnored(profile), links.status(for: profile, in: footer) != .missing {
      let choices = footer.choices(for: profile)
      if !choices.isEmpty {
        Button(links.hasManualLink(profile) ? "Relink Account…" : "Link Account…") {
          choosing = true
        }
        .buttonStyle(StatusBarSegmentButtonStyle())
        .accessibilityIdentifier("dashboard.link")
        .popover(isPresented: $choosing, arrowEdge: .bottom) {
          VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Link this \(profile.backend.name) profile").font(.headline)
            ForEach(choices) { entry in
              Button(entry.label) {
                links.link(profile, to: entry.id, in: footer)
                choosing = false
              }
              .accessibilityIdentifier("dashboard.choice")
            }
            Button("Ignore Profile") {
              links.ignore(profile)
              choosing = false
            }
            .accessibilityIdentifier("dashboard.ignore")
          }
          .padding()
          .fixedSize()
        }
      }
    }
  }
}
