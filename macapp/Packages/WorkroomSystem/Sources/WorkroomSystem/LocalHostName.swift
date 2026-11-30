import Foundation
import SystemConfiguration

/// This Mac's local hostname, as System Settings > General > Sharing shows it, without `.local`:
/// `Joels-MacBook-Pro` (#839).
public enum LocalHostName {
  /// Read from the System Configuration store: a local read, safe on the main thread. macOS keeps
  /// it ASCII letters, digits and hyphens, so it can go into a slug or a name Railway is sent as-is,
  /// as the free-text Computer Name can't. Never use `ProcessInfo.hostName` or `Host.current()` to
  /// name this Mac: they resolve the name over DNS/mDNS, which blocked "Use This Project" for 35 s
  /// and raised the Local Network prompt. Nil when none is set.
  public static var current: String? {
    guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else {
      return nil
    }
    return name
  }
}
