import Foundation
import WorkroomDomain

// Debug only, as the rest of the fixture (`UITestFixture.swift`, ADR 0022).
#if DEBUG

  /// A fixture launch's `workroom agent-hooks` (#768): answers as the CLI would on a Mac with
  /// all supported agents, keeping whether the hooks are installed in memory, and runs nothing,
  /// so a UI test's Install installs nothing anywhere. Each answer takes a moment, as the CLI's
  /// does, so the offer's Installing state is on screen long enough to see.
  final class FixtureAgentHooks: @unchecked Sendable {
    static let shared = FixtureAgentHooks()

    private let lock = NSLock()
    private var installed = false

    func run(_ arguments: [String], home: String) async -> AgentHooksReport {
      try? await Task.sleep(for: .milliseconds(400))
      let isInstalled: Bool = lock.withLock {
        switch arguments.first {
        case "install": installed = true
        case "remove": installed = false
        default: break
        }
        return installed
      }
      let changed = arguments.first != "status"
      let state: AgentHooksState = isInstalled ? .installed : .notInstalled
      return AgentHooksReport(
        folder: home + "/.local/share/workroom/agent-plugin",
        profiles: [
          .init(agent: .claude, path: home + "/.claude", state: state, changed: changed),
          .init(agent: .codex, path: home + "/.codex", state: state, changed: changed),
          .init(agent: .pi, path: home + "/.pi/agent", state: state, changed: changed),
          .init(agent: .omp, path: home + "/.omp/agent", state: state, changed: changed),
        ],
        owners: isInstalled ? [AgentHooksInstaller.thisAppOwner] : [])
    }
  }

#endif
