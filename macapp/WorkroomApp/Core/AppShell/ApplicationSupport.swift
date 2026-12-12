import Foundation

extension AppEnvironment {
  /// The `HOME` a UI-test or fixture launch was given, nil for any other launch. macOS finds
  /// Application Support from the user's record, not `HOME`, so without this a fixture launched
  /// with a throwaway `HOME` would still keep its sessions, layouts and config in the developer's
  /// real Library.
  static var launchHome: String? {
    guard isUILaunch, let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/")
    else { return nil }
    return home
  }
}

extension FileManager {
  /// This launch's Application Support: under `home` when given (`AppEnvironment.launchHome`, a
  /// fixture's throwaway `HOME`), else the user's own. Every folder the app keeps there is found
  /// through this.
  func applicationSupport(home: String? = AppEnvironment.launchHome) -> URL {
    if let home {
      return URL(fileURLWithPath: home, isDirectory: true)
        .appendingPathComponent("Library/Application Support", isDirectory: true)
    }
    return urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  }
}
