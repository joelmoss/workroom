import AppKit
import Combine
import Observation

/// Installation state only. A successful version check never authorises background collection.
@MainActor
@Observable
final class CodexBarConnection {
  nonisolated static let minimum = SemanticVersion("0.87.0")!
  typealias Search =
    @MainActor (URL?, CodexBarInstallation.Rejections) async -> CodexBarInstallation.Discovery

  private let search: Search
  private let saveSelection: (URL?) -> Void
  private var observers = Set<AnyCancellable>()
  private var rejections = CodexBarInstallation.Rejections()
  private var pending: Task<Void, Never>?
  private(set) var selected: URL?
  private(set) var discovery: CodexBarInstallation.Discovery?
  private(set) var lastCheck: Date?
  var checking: Bool { pending != nil }

  var installation: CodexBarInstallation? {
    guard case .found(let copy) = discovery else { return nil }
    return copy
  }

  init(
    selected: URL? = nil, saveSelection: @escaping (URL?) -> Void = { _ in },
    search: @escaping Search
  ) {
    self.selected = selected
    self.saveSelection = saveSelection
    self.search = search
  }

  func start() {
    guard observers.isEmpty else { return }
    let workspace = NSWorkspace.shared.notificationCenter
    workspace.publisher(for: NSWorkspace.didLaunchApplicationNotification)
      .merge(with: workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification))
      .filter { notification in
        let app =
          notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        return app?.bundleIdentifier == CodexBarInstallation.bundleID
      }
      .merge(
        with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      )
      .sink { [weak self] _ in
        Task { @MainActor in self?.check() }
      }
      .store(in: &observers)
    check()
  }

  @discardableResult
  func select(_ url: URL?) -> Task<Void, Never> {
    selected = url
    lastCheck = nil
    saveSelection(url)
    discovery = nil
    return check(retry: true)
  }

  /// Dashboard callers report executable failures here, never provider or account errors.
  @discardableResult
  func executableFailed(_ executable: URL) -> Task<Void, Never>? {
    guard installation?.executable == executable else { return nil }
    discovery = nil
    return check()
  }

  @discardableResult
  func check(retry: Bool = false) -> Task<Void, Never> {
    pending?.cancel()
    if retry { rejections = CodexBarInstallation.Rejections() }
    let task = Task { [search, selected, rejections, weak self] in
      let result = await search(selected, rejections)
      guard !Task.isCancelled else { return }
      self?.pending = nil
      if result != .cancelled {
        self?.lastCheck = Date()
        self?.discovery = result
      }
    }
    pending = task
    return task
  }
}

extension CodexBarInstallation.Source {
  var title: String {
    switch self {
    case .runningApp: "Running app"
    case .installedApp: "Installed app"
    case .path: "Login shell PATH"
    case .selected: "Selected CLI"
    }
  }
}

extension DashboardDiagnostics {
  @MainActor
  init(connection: CodexBarConnection) {
    let copy: CodexBarInstallation?
    let state: String
    switch connection.discovery {
    case .found(let installation):
      copy = installation
      state = "Compatible"
    case .outdated(let installation):
      copy = installation
      state = "Update required"
    default:
      copy = nil
      state = "Unavailable"
    }
    let source = connection.selected == nil ? "Automatic discovery" : "Selected CLI"
    guidance = nil
    text = """
      Connection: \(connection.checking ? "Checking" : state)
      Source: \(copy?.source.title ?? source)
      Version: \(copy?.version.core.map(String.init).joined(separator: ".") ?? "Unknown")
      Mode: Version check only
      Last check: \(connection.lastCheck?.ISO8601Format() ?? "Never")
      Accounts: Not checked
      """
  }
}
