import SwiftUI
import WorkroomDomain

/// Settings ▸ Labs (#754): features still being built, one row each, with its own switch. Every
/// switch is app-wide and off by default.
struct LabsSettingsPane: View {
  static let header =
    "These features are still being built. They're experimental, so they may change or be "
    + "removed, and may have rough edges."
  static let agentsDescription = "See every coding agent at a glance, and answer its requests."
  static let agentsNote = "Adds Agents to the sidebar and ⌥⌘A. Installs nothing until you ask."

  /// The turn-off confirmation's title: it removes the hooks only when no one else on this Mac
  /// uses them (`otherOwners`).
  static func turnOffTitle(otherOwners: [String]) -> String {
    otherOwners.isEmpty ? "Turn off Agents and remove its hooks?" : "Turn off Agents?"
  }

  /// What turning Agents off does with the hooks: removed everywhere when only this app uses them;
  /// otherwise kept on this Mac for the others, with Remove as the way to take them away for all.
  static func turnOffMessage(otherOwners: [String]) -> String {
    let released = "Any request waiting for your answer goes back to its terminal."
    guard let (others, plural) = AgentHooksInstaller.othersPhrase(otherOwners) else {
      return "Workroom's hooks for \(CodingAgent.namesWithAnd) are removed from this Mac and every "
        + "host. A host that isn't connected loses them the next time Workroom connects to it. "
        + released
    }
    let them = plural ? "them" : "it"
    return
      "\(others.prefix(1).uppercased() + others.dropFirst()) \(plural ? "use" : "uses") Workroom's hooks for \(CodingAgent.namesWithAnd) on "
      + "this Mac too, so they stay installed here for \(them). On each host, they're removed "
      + "unless another app still uses them there. To remove them for every app, cancel and click "
      + "Remove under Agents. \(released)"
  }

  static func turnOffHelp(otherOwners: [String]) -> String {
    otherOwners.isEmpty
      ? "Turn off Agents and remove Workroom's hooks from this Mac and every host"
      : "Turn off Agents. Its hooks stay installed for the other apps that use them"
  }

  private var lab: AgentsLab { .shared }
  private var installer: AgentHooksInstaller { .shared }
  @State private var confirmingTurnOff = false

  var body: some View {
    // Read here, not only in the binding's getter, so the view follows a change from elsewhere.
    let isOn = lab.isOn
    Form {
      Section {
        VStack(alignment: .leading, spacing: 4) {
          // Off with hooks installed asks first; the switch stays on until that is confirmed.
          Toggle(
            isOn: Binding(
              get: { isOn },
              set: { on in
                if installer.requestLab(on) == .confirmTurnOff { confirmingTurnOff = true }
              })
          ) {
            Text("Agents")
            Text(Self.agentsDescription)
          }
          .help("Turn on Agents. \(Self.agentsNote)")
          .accessibilityIdentifier("settings.control.agentsLab")

          Text(Self.agentsNote)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("settings.control.agentsLabNote")
        }

        AgentsLabDetail()
      } header: {
        Text(Self.header)
          .font(.caption)
          .fontWeight(.regular)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("settings.labs.header")
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .alert(
      Self.turnOffTitle(otherOwners: installer.otherOwners), isPresented: $confirmingTurnOff
    ) {
      Button("Turn Off Agents", role: .destructive) { installer.confirmTurnOff() }
        .help(Self.turnOffHelp(otherOwners: installer.otherOwners))
      Button("Cancel", role: .cancel) {}
        .help("Keep Agents on, with its hooks")
    } message: {
      Text(Self.turnOffMessage(otherOwners: installer.otherOwners))
    }
    // Each program's state, asked as the pane opens and as Agents goes on: only then, since
    // asking runs Claude Code and Codex.
    .task(id: isOn) {
      if isOn || installer.hasSomethingToRemove { installer.refresh() }
    }
  }
}
