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
  @State private var custom = false
  @State private var account: DashboardFooter.Entry.ID?
  @State private var choosingFolder = false
  @State private var folderError: String?
  @State private var moving: DashboardProfile?

  private var profiles: [DashboardProfile] {
    var known = links.profiles
    if let footer { known.formUnion(footer.profileEvidence.keys) }
    return known.sorted {
      ($0.backend.rawValue, $0.directory) < ($1.backend.rawValue, $1.directory)
    }
  }

  var body: some View {
    Section {
      if loading {
        Text("Checking usage…")
      } else if footer == nil {
        Text("CodexBar didn’t return any usage data. Your links are saved.")
      } else if footer?.linkableIDs.isEmpty == true {
        Text(
          "No accounts can be linked yet. CodexBar needs to identify the same account across readings."
        )
      }
      ForEach(profiles, id: \.self) { profile in
        profileRow(profile)
      }
      if adding {
        editor
      } else if footer?.linkableIDs.isEmpty == false {
        Button("Link Account…") { beginAdding() }
          .accessibilityIdentifier("dashboard.addProfile")
      }
    } header: {
      VStack(alignment: .leading, spacing: Spacing.xs) {
        Text("Account matching")
        Text(
          "For each terminal, Workroom tries to match the agent’s login to a CodexBar account. "
            + "If it can’t, link the agent’s settings folder to the account you use with it."
        )
        .font(.callout).fontWeight(.regular).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    } footer: {
      Color.clear.frame(height: Spacing.m).accessibilityHidden(true)
    }
  }

  private func profileRow(_ profile: DashboardProfile) -> some View {
    let status = links.status(for: profile, in: footer)
    let presentation = status.presentation
    let standard = profile.backend == .claude ? "~/.claude" : "~/.codex"
    let folder = profile.directory.isEmpty ? standard : profile.directory
    return HStack(spacing: Spacing.m) {
      CodingAgentUsageSegment.logo(profile.backend).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: Spacing.xs) {
        HStack(spacing: Spacing.s) {
          Text(profile.backend.name).fixedSize()
          if let account = presentation.account {
            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(account).accessibilityLabel(presentation.description)
          }
        }
        .fontWeight(.medium)
        HStack(spacing: Spacing.xs) {
          Text(folder)
            .lineLimit(1).truncationMode(.middle)
            .help(folder).textSelection(.enabled)
          if let match = presentation.match {
            Text("·").accessibilityHidden(true)
            Text(match).fixedSize()
          }
        }
        .font(.callout).foregroundStyle(.secondary)
        if presentation.account == nil {
          Text(presentation.description).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 0)
      profileActions(profile, status: status)
        .controlSize(.small)
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private func profileActions(
    _ profile: DashboardProfile, status: DashboardPaneLinks.Status
  ) -> some View {
    let manual = links.hasManualLink(profile)
    let choices = footer?.choices(for: profile) ?? []
    Group {
      if links.isIgnored(profile) {
        Button("Undo Ignore") { links.undoIgnore(profile) }
          .accessibilityIdentifier("dashboard.undoIgnore")
      } else {
        HStack {
          if status == .missing || links.directoryReplaced(profile) {
            Button("Locate Profile…") { beginAdding(moving: profile) }
              .disabled(adding)
          }
          if status == .unlinked || status == .loginChanged, let footer, !choices.isEmpty {
            Menu("Link Account…") {
              ForEach(choices) { entry in
                Button(entry.label) { links.link(profile, to: entry.id, in: footer) }
              }
            }
            .fixedSize()
            .accessibilityIdentifier("dashboard.linkAccount")
          }
          if manual {
            Button("Remove Link") { links.remove(profile) }
              .accessibilityIdentifier("dashboard.removeLink")
          } else {
            Button("Ignore Profile") { links.ignore(profile) }
              .accessibilityIdentifier("dashboard.ignoreAutomatic")
          }
        }
        .disabled(moving == profile)
      }
    }
  }

  private func beginAdding(moving profile: DashboardProfile? = nil) {
    moving = profile
    backend = profile?.backend ?? .claude
    if profile == nil, footer?.linkableIDs.contains(where: { $0.provider == "claude" }) == false {
      backend = .codex
    }
    directory = ""
    custom = profile != nil
    account = nil
    folderError = nil
    adding = true
  }

  private var editor: some View {
    let defaultFolder = backend == .claude ? "~/.claude" : "~/.codex"
    let path = custom ? directory : ""
    let profile = custom && path.isEmpty ? nil : DashboardProfile(local: backend, directory: path)
    let duplicate = profile.map { !links.canAdd($0, moving: moving, in: footer) } == true
    let valid = profile != nil && !duplicate
    let choices = accountChoices(for: profile)
    let selected = choices.first { $0.id == account }
    return VStack(alignment: .leading, spacing: Spacing.l) {
      Text(moving == nil ? "Link Account" : "Locate Profile").font(.headline)
      VStack(spacing: Spacing.m) {
        HStack {
          Text("Agent")
          Spacer()
          Picker("Agent", selection: $backend) {
            ForEach(CodingAgent.allCases, id: \.self) { agent in
              Text(agent.name).tag(agent)
            }
          }
          .disabled(moving != nil)
          .onChange(of: backend) { directory = "" }
        }
        HStack {
          Text("Account")
          Spacer()
          if choices.isEmpty {
            Text(loading ? "Checking usage…" : "No eligible \(backend.name) accounts.")
              .foregroundStyle(.secondary)
          } else {
            Picker("Account", selection: $account) {
              Text("Choose an account…").tag(nil as DashboardFooter.Entry.ID?)
              ForEach(choices) { entry in
                Text(entry.label).tag(Optional(entry.id))
              }
            }
            .accessibilityIdentifier("dashboard.profileAccount")
          }
        }
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
          VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Settings folder")
            Group {
              if custom {
                Text("Select the folder where \(backend.name) keeps this account’s settings.")
              } else {
                Text(
                  "Use \(defaultFolder) unless you’ve set \(backend.name) to use another folder.")
              }
            }
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          VStack(alignment: .trailing, spacing: Spacing.s) {
            Picker("Settings folder", selection: $custom) {
              Text("Default").tag(false)
              Text("Custom Folder").tag(true)
            }
            .pickerStyle(.segmented)
            .fixedSize(horizontal: true, vertical: false)
            if custom {
              HStack {
                TextField("Folder path", text: $directory, prompt: Text("/path/to/settings"))
                  .textFieldStyle(.roundedBorder)
                  .accessibilityIdentifier("dashboard.profileDirectory")
                Button("Choose…") { choosingFolder = true }
              }
            }
            if let folderError { Text(folderError) }
            if profile == nil && !path.isEmpty {
              Text("Start the folder path with /.")
            } else if duplicate {
              Text("This settings folder is already listed.")
            }
          }
        }
      }
      .labelsHidden()
      .pickerStyle(.menu)
      Divider()
      HStack {
        Spacer()
        Button("Cancel") { finishAdding() }.keyboardShortcut(.cancelAction)
        Button(moving == nil ? "Link Account" : "Locate Profile") {
          guard let profile, let footer, let selected else { return }
          links.link(profile, to: selected.id, in: footer, moving: moving)
          finishAdding()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!valid || selected == nil)
        .accessibilityIdentifier("dashboard.addAccount")
      }
    }
    .formStyle(.columns)
    .onChange(of: profile) { folderError = nil }
    .onChange(of: choices.map(\.id), initial: true) {
      if selected == nil { account = choices.count == 1 ? choices.first?.id : nil }
    }
    .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
      switch result {
      case .success(let url): directory = url.path
      case .failure(let error): folderError = error.localizedDescription
      }
    }
  }

  private func accountChoices(for profile: DashboardProfile?) -> [DashboardFooter.Entry] {
    guard let footer else { return [] }
    if let profile { return footer.choices(for: profile) }
    let group = footer.groups.first { $0.id == backend.rawValue }
    return group?.entries.filter { footer.linkableIDs.contains($0.id) } ?? []
  }

  private func finishAdding() {
    moving = nil
    adding = false
  }
}

extension DashboardPaneLinks.Status {
  fileprivate var presentation: (account: String?, match: String?, description: String) {
    switch self {
    case .ignored: (nil, nil, "Ignored")
    case .missing: (nil, nil, "Profile directory unavailable")
    case .conflict: (nil, nil, "Link paused. Check the login or remove the link.")
    case .loginChanged:
      (
        nil, nil,
        "Link paused. This folder’s Codex login has changed. Sign in to the linked account again, or link another account."
      )
    case .unavailable: (nil, nil, "Account unavailable")
    case .unlinked: (nil, nil, "No account linked")
    case .manual(let label): (label, "Linked manually", "Manual: \(label)")
    case .automatic(let label): (label, "Matched automatically", "Automatic: \(label)")
    }
  }
}
