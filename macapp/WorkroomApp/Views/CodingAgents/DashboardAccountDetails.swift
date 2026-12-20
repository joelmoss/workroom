import DesignSystem
import SwiftUI

/// The one-shot dashboard has no refresh policy. Only a monitor with a safe source supplies these.
struct DashboardDetailActions {
  var opened: ((DashboardFooter.Entry.ID) -> Void)?
  var refresh: ((DashboardFooter.Entry.ID) -> Void)?
}

extension CodingAgentUsageMonitor {
  var dashboardDetailActions: DashboardDetailActions {
    guard canRefreshDashboard else { return DashboardDetailActions() }
    return DashboardDetailActions(
      opened: { self.refreshDashboardIfDue(for: $0) },
      refresh: { self.refreshDashboard(for: $0) })
  }
}

struct DashboardAccountDetails: View {
  let name: String
  let entry: DashboardFooter.Entry
  let showUsed: Bool
  let loading: Bool
  let actions: DashboardDetailActions

  @Environment(\.themeTokens) private var tokens
  @Environment(\.openSettings) private var openSettings
  @Environment(\.dismiss) private var dismiss
  @FocusState private var focused: Bool
  @State private var openedAt = Date()
  @State private var application: URL?
  @State private var openFailed = false
  private let width = CodingAgentUsageDetailView.popoverWidth

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.l) {
      TimelineView(.periodic(from: openedAt, by: 60)) { context in
        // AppKit anchors the opening animation using the first layout, before geometry callbacks.
        let content = reading(at: context.date).fixedSize(horizontal: false, vertical: true)
        ViewThatFits(in: .vertical) {
          content
          ScrollView { content }.frame(height: 400)
        }
        .frame(maxHeight: 400)
        .fixedSize(horizontal: false, vertical: true)
      }
      Divider()
      TimelineView(.explicit([openedAt, entry.retryAfter].compactMap { $0 }.sorted())) { context in
        controls(at: context.date)
      }
      #if DEBUG
        if let fixture = UITestFixture.scheduledDashboard {
          if loading {
            Button("Fail request \(fixture.requests)") { fixture.failRequest() }
          } else {
            Button("Advance after request \(fixture.requests)") { fixture.advance() }
          }
        }
      #endif
    }
    .padding(Spacing.xl)
    .frame(width: width)
    .lineLimit(nil)
    // Without keyboard navigation enabled, the buttons don't take focus and Escape can go to
    // the terminal instead of closing the popover.
    .focusable()
    .focusEffectDisabled()
    .focused($focused)
    .onExitCommand { dismiss() }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("terminal.statusBar.codingAgentUsage.detail")
    .onAppear {
      focused = true
      actions.opened?(entry.id)
    }
    .task {
      #if DEBUG
        guard UITestFixture.scheduledDashboard == nil else { return }
      #endif
      let candidates = NSWorkspace.shared.urlsForApplications(
        withBundleIdentifier: "com.steipete.codexbar")
      application = await Task.detached(priority: .utility) {
        candidates.first { CodexBarInstallation.verifiedApp($0) }
      }.value
    }
  }

  private func reading(at now: Date) -> some View {
    VStack(alignment: .leading, spacing: Spacing.l) {
      VStack(alignment: .leading, spacing: Spacing.xs) {
        Text(name).font(.headline)
        if let email = entry.email { Text(email).font(.callout) }
        let metadata = [entry.plan, entry.source].compactMap { $0 }.joined(separator: " · ")
        if !metadata.isEmpty { Text(metadata).font(.caption) }
        Text(entry.age(at: now)).font(.caption).foregroundStyle(tokens.fgMuted)
        if let measuredAt = entry.measuredAt, measuredAt <= now {
          Text("Last reading: \(measuredAt.formatted(date: .abbreviated, time: .shortened))")
            .font(.caption).foregroundStyle(tokens.fgMuted)
        }
        if loading {
          ProgressView(entry.windows.isEmpty ? "Checking usage…" : "Refreshing usage…")
            .controlSize(.small)
            .accessibilityIdentifier("dashboard.refreshing")
        }
      }
      if !loading || !entry.windows.isEmpty, let warning = entry.warning(at: now) {
        notice(warning)
      }
      if let warning = entry.providerWarning { notice(warning) }
      ForEach(entry.windows.indices, id: \.self) { index in
        windowRow(entry.windows[index], at: now)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func notice(_ text: String) -> some View {
    WarningLabel(text)
      .font(.callout)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func windowRow(_ window: DashboardFooter.Window, at now: Date) -> some View {
    VStack(alignment: .leading, spacing: Spacing.xs) {
      Text("\(window.title) \(window.valueText(at: now, showUsed: showUsed))")
        .font(.callout).fontWeight(.semibold)
      if window.percentage(at: now) != nil {
        DashboardQuotaBar(
          window: window, now: now, showUsed: showUsed, width: width - 2 * Spacing.xl,
          compact: false
        ).opacity(entry.dimmed(at: now) ? 0.5 : 1)
        if let pace = window.paceSummary ?? window.quota?.pace(at: now).accessibilityDescription {
          Text(pace).font(.caption)
        }
      }
      if let reset = window.reset {
        if reset > now {
          Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
            .font(.caption).foregroundStyle(tokens.fgMuted)
        } else {
          Text("Nothing read since the reset").font(.caption)
        }
      }
    }
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private func controls(at now: Date) -> some View {
    let coolingDown = (entry.retryAfter ?? .distantPast) > now
    if coolingDown, let deadline = entry.retryAfter {
      Text("Refresh available \(deadline.formatted(date: .abbreviated, time: .standard)).")
        .font(.caption)
    }
    if openFailed { notice("Couldn’t open CodexBar. Check that it’s still installed.") }
    HStack(spacing: Spacing.s) {
      Button("Settings…") {
        SettingsRoute.shared.show(pane: .agent, account: entry.inspectorID)
        dismiss()
        openSettings()
      }
      .accessibilityIdentifier("dashboard.settings")
      if let application {
        Button("Open CodexBar") {
          Task {
            do {
              _ = try await NSWorkspace.shared.openApplication(
                at: application, configuration: .init())
              dismiss()
            } catch {
              openFailed = true
            }
          }
        }
      }
      Spacer(minLength: 0)
      Button("Refresh") { actions.refresh?(entry.id) }
        .disabled(loading || actions.refresh == nil || coolingDown)
        .help(actions.refresh == nil || coolingDown ? "Refresh is unavailable." : "Refresh usage")
        .accessibilityIdentifier("dashboard.refresh")
    }
    .controlSize(.small)
  }
}
