import Foundation

/// A host instance, independent of its current network address.
public enum HostID: Hashable, Sendable {
  case local
  case remote(UUID)
}

extension HostID {
  /// What a container an older Nightly made before #308 tells the user, wherever it is met: a
  /// connect (`RepositoryRoutingError.olderLayout`) and its driver
  /// (`HostDriverError.olderContainer`).
  public static let olderLayoutMessage =
    "This workroom's host was set up by an older Workroom Nightly, which this build can't open. "
    + "Delete the workroom and create it again."
}
