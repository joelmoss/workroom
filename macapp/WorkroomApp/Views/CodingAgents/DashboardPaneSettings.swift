import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain

/// Manage local profiles even when neither footer is visible and no terminal is running.
struct DashboardPaneSettings: View {
  let footer: DashboardFooter?
  let loading: Bool
  @Default(.dashboardPaneLinks) private var links
  @State private var adding = false
  @State private var backend: CodingAgent = .claude
  @State private var directory = ""
  @State private var moving: DashboardProfile?

  private var profiles: [DashboardProfile] {
    var known = links.profiles
    if let footer { known.formUnion(footer.profileEvidence.keys) }
    return known.sorted {
      ($0.backend.rawValue, $0.directory) < ($1.backend.rawValue, $1.directory)
    }
  }

  var body: some View {
    Section("Pane accounts") {
      if loading {
        Text("Checking usage…")
      } else if footer == nil {
        Text("CodexBar didn’t return any usage data. Your links are saved.")
      } else if profiles.isEmpty {
        Text("Link a local Claude Code or Codex profile to show its usage in matching panes.")
      }
      ForEach(profiles, id: \.self) { profile in
        profileRow(profile)
      }
      if adding {
        editor
      } else {
        Button("Add Profile…") { beginAdding() }
          .accessibilityIdentifier("dashboard.addProfile")
      }
    }
  }

  private func profileRow(_ profile: DashboardProfile) -> some View {
    let status = links.status(for: profile, in: footer)
    let manual = links.hasManualLink(profile)
    let choices = footer?.choices(for: profile) ?? []
    return VStack(alignment: .leading, spacing: Spacing.s) {
      Text(profile.backend.name).fontWeight(.medium)
      Text(profile.directory.isEmpty ? "Default (variable unset)" : profile.directory)
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      Text(status.description).foregroundStyle(.secondary)
      if links.isIgnored(profile) {
        Button("Undo Ignore") { links.undoIgnore(profile) }
          .accessibilityIdentifier("dashboard.undoIgnore")
      } else {
        HStack {
          if status == .missing || links.directoryReplaced(profile) {
            Button("Locate Profile…") { beginAdding(moving: profile) }
              .disabled(adding)
          }
          if status != .missing, let footer, !choices.isEmpty, manual || status == .unlinked {
            Menu(manual ? "Relink Account…" : "Link Account…") {
              ForEach(choices) { entry in
                Button(entry.label) { links.link(profile, to: entry.id, in: footer) }
              }
            }
            .fixedSize()
            .accessibilityIdentifier("dashboard.relink")
          }
          Button("Ignore Profile") { links.ignore(profile) }
            .accessibilityIdentifier(
              manual ? "dashboard.ignoreProfile" : "dashboard.ignoreAutomatic")
          if manual {
            Button("Remove Link") { links.remove(profile) }
              .accessibilityIdentifier("dashboard.removeLink")
          }
        }
        .controlSize(.small)
        .disabled(moving == profile)
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func beginAdding(moving profile: DashboardProfile? = nil) {
    moving = profile
    backend = profile?.backend ?? .claude
    directory = ""
    adding = true
  }

  @ViewBuilder private var editor: some View {
    Picker("Agent", selection: $backend) {
      ForEach(CodingAgent.allCases, id: \.self) { agent in
        Text(agent.name).tag(agent)
      }
    }
    .disabled(moving != nil)
    TextField(backend == .claude ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME", text: $directory)
      .accessibilityIdentifier("dashboard.profileDirectory")
    Text("Enter the full directory path. Leave it blank if the variable is unset.")
      .font(.caption)
      .foregroundStyle(.secondary)
    if let profile = DashboardProfile(local: backend, directory: directory) {
      if profiles.contains(profile) {
        Text("This profile is already listed.")
      } else {
        let choices = footer?.choices(for: profile) ?? []
        if let footer, !choices.isEmpty {
          ForEach(choices) { entry in
            Button("Link to \(entry.label)") {
              links.link(profile, to: entry.id, in: footer)
              if let moving { links.remove(moving) }
              finishAdding()
            }
            .accessibilityIdentifier("dashboard.addAccount")
          }
        } else if !loading {
          Text("CodexBar hasn’t identified any \(backend.name) accounts you can link.")
        }
        if moving == nil {
          Button("Ignore Profile") {
            links.ignore(profile)
            finishAdding()
          }
        }
      }
    } else {
      Text("Start the directory path with /.")
    }
    Button("Cancel") { finishAdding() }
  }

  private func finishAdding() {
    moving = nil
    adding = false
  }
}

extension DashboardPaneLinks.Status {
  fileprivate var description: String {
    switch self {
    case .ignored: "Ignored"
    case .missing: "Profile directory unavailable"
    case .conflict: "Link paused. Verify the login or relink this profile."
    case .unavailable: "Account unavailable"
    case .unlinked: "No account linked"
    case .manual(let label): "Manual: \(label)"
    case .automatic(let label): "Automatic: \(label)"
    }
  }
}
