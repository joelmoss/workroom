import DaemonConnection
import Foundation
import WorkroomDomain

/// What turning Settings ▸ Labs ▸ Agents off ends besides the hooks (ADR 0084): every permission
/// request a daemon holds is released with no decision, so each program's own prompt takes over,
/// and every Codex Always allow rule goes: `release {all: true}` to each host connected now. A host
/// not connected holds nothing for this app (its link is down, so the daemon released already).
/// `AgentHooksInstaller` calls it as the switch goes off.
@MainActor
enum AgentsLabTeardown {
  /// The hosts connected now. A seam for tests.
  static var connectedHosts: @Sendable () async -> [HostID] = {
    await HostConnectionManager.shared.connectedNow()
  }
  /// A host's connection, never a new one. A seam for tests.
  static var connection: @Sendable (HostID) async throws -> any HostServiceConnection = { host in
    try await HostConnectionManager.shared.programStatus(host: host)
  }
  /// False in a test process, which must never reach the developer's daemons; tests that drive
  /// it set their own seams and turn it on.
  static var isEnabled: Bool = !AppEnvironment.current.isTestProcess

  /// Sends `release {all: true}` to every connected host; returns once each has answered or
  /// failed. Fire and forget for the switch: `releaseAll()`.
  static func releaseEverywhere() async {
    guard isEnabled else { return }
    let (hosts, connection) = (await connectedHosts(), self.connection)
    await withTaskGroup(of: Void.self) { group in
      for host in hosts {
        group.addTask { try? await connection(host).releaseAll() }
      }
    }
  }

  static func releaseAll() {
    Task { await releaseEverywhere() }
  }
}
