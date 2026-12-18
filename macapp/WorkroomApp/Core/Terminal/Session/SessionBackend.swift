import Foundation

/// Whether the bundled daemon can be used right now.
///
/// The cases are diagnosed differently in a bug report: "not in this build" is a packaging fault,
/// "did not respond" is a runtime one, and only the second is worth re-probing, which is what
/// `probeRetryInterval` does. Nothing stores this: it is a fact about the machine's live
/// processes, answered by asking them.
enum SessionBackendAvailability: Equatable, Sendable {
  case ready(version: String)
  case notBundled
  case unhealthy(reason: String)

  var isReady: Bool {
    if case .ready = self { return true }
    return false
  }
}
