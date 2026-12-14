import AppKit
import Defaults
import UniformTypeIdentifiers

/// Settings ▸ Editor's **Open text files in Workroom** (#949, ADR 0092): this build as the Mac's
/// default app for a fixed list of text file types, so Finder, `open` and other apps open them in
/// a file tab. Workroom is listed under Open With for every text file either way (its document
/// types, at rank Alternate); this only changes the default.
///
/// Turning it on keeps the app each type had, and turning it off gives each type back to it, or to
/// TextEdit when it had none or that app is gone. What the toggle shows is read from Launch
/// Services each time (`state`), so a change made in Finder's Get Info shows too.
@MainActor
struct TextFileDefaults {
  /// What Launch Services is asked and told. A seam for tests.
  struct LaunchServices {
    /// The app that opens `type` now, nil when none does.
    var handler: (UTType) -> URL?
    /// Makes the app at the URL the default for `type`. macOS may ask the user to confirm.
    var setHandler: (URL, UTType) async throws -> Void
    /// The bundle id of the app at a URL.
    var bundleID: (URL) -> String?
    /// Whether an app is still at a URL, read off the main actor: it may be on a stalled volume.
    var exists: (URL) async -> Bool

    static var live: LaunchServices {
      LaunchServices(
        handler: { NSWorkspace.shared.urlForApplication(toOpen: $0) },
        setHandler: { try await NSWorkspace.shared.setDefaultApplication(at: $0, toOpen: $1) },
        bundleID: { Bundle(url: $0)?.bundleIdentifier },
        exists: { url in
          let path = url.path
          // One that can't be told in time is gone: TextEdit takes its types.
          return await GitRepositoryProbe.blockingRead("app-exists\u{0}\(path)", timeout: 3) {
            FileManager.default.fileExists(atPath: path)
          } ?? false
        })
    }
  }

  /// Whether Workroom is the default for the claimed types: all of them, none, or some.
  enum State: Equatable {
    case on
    case off
    case mixed(claimed: Int, of: Int)
  }

  var services: LaunchServices = .live
  /// This build: where it is and its bundle id.
  var app: URL = Bundle.main.bundleURL
  var appID: String = Bundle.main.bundleIdentifier ?? ""
  /// The types the toggle claims. A seam for tests.
  var types: [UTType] = TextFileDefaults.claimedTypes
  /// Where each claimed type's earlier app is kept, by type identifier.
  var saved: Defaults.Key<[String: String]> = .textFileAppsBefore

  /// Where a type with no earlier app goes back to.
  static let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")

  /// The types the toggle makes Workroom the default for: the system's text types named below,
  /// then whatever type this Mac gives each extension below, when it is text. Checked as text so a
  /// `.ts` this Mac calls a video is never claimed. Each type once, in that order. Read once: the
  /// Settings pane makes a `TextFileDefaults` each time it redraws.
  static let claimedTypes: [UTType] = {
    let named = [
      "public.plain-text", "public.source-code", "public.script", "public.shell-script",
      "public.json", "public.yaml", "public.xml", "net.daringfireball.markdown",
    ].compactMap { UTType($0) }
    let byExtension = claimedExtensions.compactMap { UTType(filenameExtension: $0) }
      .filter { $0.conforms(to: .text) && !$0.conforms(to: .html) }
    var seen: Set<String> = []
    return (named + byExtension).filter { seen.insert($0.identifier).inserted }
  }()

  /// Extensions of text files a developer opens, whatever types this Mac gives them. Workroom
  /// declares its own type for the ones macOS doesn't know (`project.yml`).
  static let claimedExtensions = [
    "txt", "text", "md", "markdown", "json", "jsonc", "yaml", "yml", "toml", "xml", "ini", "conf",
    "cfg", "env", "log", "sh", "bash", "zsh", "fish", "py", "rb", "erb", "rake", "js", "mjs",
    "cjs", "jsx", "tsx", "mts", "cts", "swift", "c", "h", "cc", "cpp", "hpp", "m", "mm", "go",
    "rs", "java", "kt", "kts", "css", "scss", "sass", "less", "sql", "lua", "pl", "php", "ex",
    "exs", "erl", "hs", "ml", "scala", "clj", "dart", "r", "vue", "svelte", "graphql", "proto",
    "tf", "nix", "diff", "patch",
  ]

  /// Whether this build may become the default: never a Dev build, so working on Workroom can't
  /// take over the developer's files.
  var isAllowed: Bool { !Self.isDevBuild(appID) }

  nonisolated static func isDevBuild(_ bundleID: String) -> Bool {
    bundleID.hasPrefix("com.developwithstyle.workroom.dev")
      || bundleID.hasPrefix("com.developwithstyle.workroom.tests")
  }

  /// Whether `bundleID` is a build of Workroom: stable, Nightly or Dev.
  nonisolated static func isWorkroom(_ bundleID: String?) -> Bool {
    bundleID.map {
      $0 == "com.developwithstyle.workroom" || $0.hasPrefix("com.developwithstyle.workroom.")
    } ?? false
  }

  /// Whether this build opens `type` now.
  private func isOurs(_ type: UTType) -> Bool {
    services.handler(type).flatMap(services.bundleID) == appID
  }

  /// How many of the claimed types this build opens now.
  var state: State {
    let claimed = types.filter(isOurs).count
    if claimed == 0 { return .off }
    return claimed == types.count ? .on : .mixed(claimed: claimed, of: types.count)
  }

  /// Makes this build the default for every claimed type it isn't yet, keeping the app each had.
  /// The number of types it couldn't set.
  @discardableResult
  func turnOn() async -> Int {
    guard isAllowed else { return types.count }
    var failed = 0
    for type in types where !isOurs(type) {
      // Kept before the change, each one: a quit part way through (macOS may ask to confirm each
      // type) leaves every type changed so far able to go back.
      if let current = services.handler(type), !Self.isWorkroom(services.bundleID(current)) {
        Defaults[saved][type.identifier] = current.path
      }
      do {
        try await services.setHandler(app, type)
      } catch {
        failed += 1
      }
    }
    return failed
  }

  /// Gives every claimed type this build opens back to the app it had, or TextEdit, and forgets
  /// those apps. A type another app has taken since is left to it. The number it couldn't set.
  @discardableResult
  func turnOff() async -> Int {
    var before = Defaults[saved]
    var failed = 0
    for type in types where isOurs(type) {
      var app = Self.textEdit
      if let earlier = before[type.identifier].map({ URL(fileURLWithPath: $0) }),
        await services.exists(earlier)
      {
        app = earlier
      }
      do {
        try await services.setHandler(app, type)
        before[type.identifier] = nil
      } catch {
        failed += 1
      }
    }
    // A type no longer ours keeps no earlier app: there is nothing to give back.
    before = before.filter { id in types.contains { $0.identifier == id.key && isOurs($0) } }
    Defaults[saved] = before
    return failed
  }

  // MARK: Open with Default App

  /// Opens a file of this Mac in its default app, never in Workroom (ADR 0092): a file a file tab
  /// can't show would come straight back. When Workroom is its default, the next app registered for
  /// it opens it; with none, it shows in Finder.
  static func openOutsideWorkroom(
    _ url: URL, workspace: NSWorkspace = .shared,
    reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
  ) {
    let id: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    guard let app = workspace.urlForApplication(toOpen: url), isWorkroom(id(app)) else {
      workspace.open(url)
      return
    }
    guard let other = nextApp(for: workspace.urlsForApplications(toOpen: url), bundleID: id)
    else { return reveal(url) }
    workspace.open([url], withApplicationAt: other, configuration: NSWorkspace.OpenConfiguration())
  }

  /// The first of `apps` that isn't Workroom.
  nonisolated static func nextApp(for apps: [URL], bundleID: (URL) -> String?) -> URL? {
    apps.first { !isWorkroom(bundleID($0)) }
  }
}
