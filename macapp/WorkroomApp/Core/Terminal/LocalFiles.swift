import Foundation
import UniformTypeIdentifiers

/// What a file on this Mac is, for the clicks that open one (#906). Every call here touches the
/// file system, so each runs off the main actor, bounded (`GitRepositoryProbe.blockingRead`): a
/// path on a hung mount must never hang the app.
enum LocalFiles {
  /// What a ⌘-click on `file`, a path that existed when the click resolved it, does.
  static func classify(_ file: TerminalLinkOpener.ResolvedFile) -> TerminalLinkOpener.LocalHit {
    var folder: ObjCBool = false
    _ = FileManager.default.fileExists(atPath: file.path, isDirectory: &folder)
    if folder.boolValue { return .folder(file.path) }
    let url = URL(fileURLWithPath: file.path)
    guard isUnshowable(url) else { return .file(file) }
    if let inert = inertFile(url) { return .openInApp(inert) }
    return .revealInFinder(url)
  }

  /// Whether a file tab can't show `url`, as `FileDocument` judges it: over 8 MB, or not text (a
  /// NUL in its first 8 KB).
  static func isUnshowable(_ url: URL) -> Bool {
    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size > FileContentLoader.maxBytes
    {
      return true
    }
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    let head = (try? handle.read(upToCount: 8192)) ?? Data()
    return head.contains(0)
  }

  /// The file `url` names, links and aliases followed, when its default app only shows it: an
  /// image, audio or video, a PDF or a font, and not executable. Nil for anything else, which
  /// Workroom shows in Finder instead of opening: a ⌘-click names whatever a terminal printed, a
  /// repository's own files included, and opening an app, installer, script or location file
  /// runs it. An allowlist, judged on the file itself, since a link named `logo.png` may lead to
  /// `run.command`, and LaunchServices opens what it leads to.
  static func inertFile(_ url: URL) -> URL? {
    let resolved = resolvedFile(url)
    guard !runsCode(resolved), let type = UTType(filenameExtension: resolved.pathExtension) else {
      return nil
    }
    let inert: [UTType] = [.image, .audiovisualContent, .pdf, .font]
    return inert.contains(where: { type.conforms(to: $0) }) ? resolved : nil
  }

  /// Whether opening `url` in its default app would run it, links and aliases followed: a folder
  /// (an app is one), an executable, or an app, installer, script or location file by its type.
  /// A file tab's Open with Default App, a deliberate click, is refused only for these.
  static func runsCode(_ url: URL) -> Bool {
    let resolved = resolvedFile(url)
    var folder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &folder),
      !folder.boolValue, !FileManager.default.isExecutableFile(atPath: resolved.path)
    else { return true }
    let ext = resolved.pathExtension.lowercased()
    if launchingExtensions.contains(ext) { return true }
    guard let type = UTType(filenameExtension: ext) else { return false }
    let runs: [UTType] = [
      .executable, .application, .applicationBundle, .script, .package, .internetShortcut,
    ]
    return runs.contains { type.conforms(to: $0) }
  }

  /// Extensions whose app runs them, whatever type this Mac gives them.
  private static let launchingExtensions: Set<String> = [
    "app", "command", "tool", "terminal", "pkg", "mpkg", "webloc", "fileloc", "inetloc",
    "workflow", "action", "scpt", "scptd", "applescript", "jar", "prefpane", "saver",
    "systemextension", "kext", "shortcut", "url",
  ]

  /// `url` with its links and any Finder alias followed: what LaunchServices would open.
  private static func resolvedFile(_ url: URL) -> URL {
    let resolved = url.resolvingSymlinksInPath()
    guard let alias = try? URL(resolvingAliasFileAt: resolved) else { return resolved }
    return alias.resolvingSymlinksInPath()
  }
}
