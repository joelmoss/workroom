import DesignSystem
import SwiftUI
import WorkroomDomain

/// What Settings ▸ Labs shows under the Agents switch (#754, #768, #769): Workroom's hooks for
/// Claude Code and Codex and its extension for Pi and Oh My Pi (all "hooks" to the user), each
/// program's state on this Mac, Install and Remove. It shows whether
/// the switch is on or off, so hooks still installed after the switch went off (another
/// Workroom app's, or a removal that didn't go through) can still be removed; with the switch off
/// and nothing to remove, it shows nothing. Install shows only while the switch is on.
struct AgentsLabDetail: View {
  static let extensionNote =
    "In Workroom, Oh My Pi waits for the full batch before starting subagents. "
    + "In other terminals, the extension keeps the current Pi or Oh My Pi transcript open "
    + "read-only so you don't resume it twice."
  static let hooksDescription =
    "Workroom's hooks tell the Agents tab what \(CodingAgent.namesWithAnd) are doing on this "
    + "Mac and every host. \(extensionNote)"
  static let codexReviewNote =
    "Codex asks you to review new hooks once: run /hooks in Codex and approve Workroom's."
  /// Who else on this Mac uses the hooks (`otherOwners`), or nil for no one.
  static func otherAppsNote(_ owners: [String]) -> String? {
    guard let (others, plural) = AgentHooksInstaller.othersPhrase(owners) else { return nil }
    return "\(others.prefix(1).uppercased() + others.dropFirst()) \(plural ? "use" : "uses") "
      + "them on this Mac too, so they stay for \(plural ? "them" : "it") when Agents is off "
      + "here. Remove takes them away for every app."
  }

  private var installer: AgentHooksInstaller { .shared }
  private var lab: AgentsLab { .shared }
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let isOn = lab.isOn
    if isOn || installer.hasSomethingToRemove || installer.notice != nil
      || installer.hostsAwaitingRemoval > 0
    {
      LabeledContent {
        actions(isOn: isOn)
      } label: {
        Text("Hooks")
        Text(Self.hooksDescription)
          .fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityIdentifier("settings.labs.agentHooks")

      ForEach(CodingAgent.allCases, id: \.self) { program in
        programRow(program)
      }

      if let note {
        Text(note)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("settings.labs.agentHooks.note")
      }

      if let notice = installer.notice {
        Label {
          Text(notice)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(tokens.warning)
        }
        .help(notice)
        .accessibilityIdentifier("settings.labs.agentHooks.notice")
      }
    }
  }

  // MARK: - Parts

  @ViewBuilder private func actions(isOn: Bool) -> some View {
    HStack(spacing: Spacing.m) {
      if let working = installer.working {
        HStack(spacing: Spacing.s) {
          ProgressView().controlSize(.small)
          Text(Self.progress(working))
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .help(Self.progress(working))
        .transition(.opacity)
      }
      if isOn, canInstall {
        Button("Install") { installer.install() }
          .disabled(installer.isWorking)
          .help(
            "Install Workroom's hooks for \(CodingAgent.namesWithAnd) on this Mac now, and on each host "
              + "as Workroom connects to it. Codex asks you to review them once."
          )
          .accessibilityIdentifier("settings.labs.agentHooks.install")
      }
      if installer.hasSomethingToRemove {
        Button("Remove") { installer.removeEverywhere() }
          .disabled(installer.isWorking)
          .help(
            "Remove Workroom's hooks for \(CodingAgent.namesWithAnd) from this Mac and every host, for "
              + "every Workroom app. A host that isn't connected loses them the next time "
              + "Workroom connects to it."
          )
          .accessibilityIdentifier("settings.labs.agentHooks.remove")
      }
    }
    .controlSize(.small)
    .animation(.smooth(duration: 0.2), value: installer.working)
  }

  private func programRow(_ program: CodingAgent) -> some View {
    let state = installer.programs[program] ?? .checking
    return LabeledContent {
      AgentHooksStateLabel(state: state, program: program)
    } label: {
      Text(program.name)
      if case .failed(let why) = state {
        Text(why)
      }
    }
    .accessibilityIdentifier("settings.labs.agentHooks.\(program.rawValue)")
  }

  /// Install is offered until it's chosen, so someone who runs the programs only on hosts (both
  /// not found here) can still install there; once chosen, while this Mac has a program to install
  /// for or an install failed.
  private var canInstall: Bool {
    installer.choice != .installed
      || installer.programs.values.contains { state in
        switch state {
        case .notInstalled, .failed: true
        case .checking, .installed, .notFound: false
        }
      }
  }

  private var note: String? {
    var lines: [String] = []
    if installer.programs[.codex] == .installed { lines.append(Self.codexReviewNote) }
    if let others = Self.otherAppsNote(installer.otherOwners) { lines.append(others) }
    if let waiting = Self.awaitingNote(installer.hostsAwaitingRemoval) { lines.append(waiting) }
    return lines.isEmpty ? nil : lines.joined(separator: " ")
  }

  /// What Remove left to do on hosts that weren't connected, or nil when nothing waits.
  static func awaitingNote(_ hosts: Int) -> String? {
    switch hosts {
    case 0: nil
    case 1: "1 host loses the hooks the next time Workroom connects to it."
    default: "\(hosts) hosts lose the hooks the next time Workroom connects to each."
    }
  }

  static func progress(_ request: AgentHooksRequest) -> String {
    switch request {
    case .install: "Installing…"
    case .removeOwn, .removeAll: "Removing…"
    case .status: "Checking…"
    }
  }
}

/// One program's hook state on this Mac, as a short label with its glyph; the tooltip says what
/// it means.
struct AgentHooksStateLabel: View {
  let state: AgentHooksState
  let program: CodingAgent
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Group {
      switch state {
      case .checking:
        HStack(spacing: Spacing.s) {
          ProgressView().controlSize(.mini)
          Text("Checking…").foregroundStyle(.secondary)
        }
      case .installed:
        Label("Installed", systemImage: "checkmark.circle.fill")
          .foregroundStyle(tokens.success)
      case .notInstalled:
        Label("Not installed", systemImage: "circle.dashed")
          .foregroundStyle(.secondary)
      case .notFound:
        Label("Not on this Mac", systemImage: "minus.circle")
          .foregroundStyle(.tertiary)
      case .failed:
        Label("Failed", systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(tokens.warning)
      }
    }
    .font(.callout)
    .help(help)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(program.name): \(help)")
  }

  private var help: String {
    switch state {
    case .checking: "Checking whether Workroom's hooks are installed for \(program.name)"
    case .installed: "Workroom's hooks are installed for \(program.name) on this Mac"
    case .notInstalled: "Workroom's hooks aren't installed for \(program.name) on this Mac"
    case .notFound:
      "Workroom didn't find \(program.rawValue) on this Mac's PATH, or its config folder isn't "
        + "there, so it has nothing to install them into"
    case .failed(let why): "\(program.name)'s hooks: \(why)"
    }
  }
}
