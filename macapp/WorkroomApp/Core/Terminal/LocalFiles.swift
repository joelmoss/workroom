import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What a file on this Mac is, for the clicks that open one (#906). Every call here touches the
/// file system, so each runs off the main actor, bounded (`GitRepositoryProbe.blockingRead`): a
/// path on a hung mount must never hang the app.
enum LocalFiles {
  /// What another app asked Workroom to open. Only the resolved paths here may be used to
  /// start a terminal. An editor open keeps the path the other app supplied.
  enum ExternalItem: Sendable, Equatable {
    case file
    case directory(String)
    case executable(path: String, editable: Bool, identity: FileIdentity)
    case unavailable
    case unsafePath
  }

  /// Compared again after confirmation, so replacing a file or editing it in place invalidates
  /// the choice. Keep both timestamps at the file system's precision.
  struct FileIdentity: Sendable, Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: time_t
    let modifiedNanoseconds: Int
    let changedSeconds: time_t
    let changedNanoseconds: Int

    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      modifiedSeconds = info.st_mtimespec.tv_sec
      modifiedNanoseconds = info.st_mtimespec.tv_nsec
      changedSeconds = info.st_ctimespec.tv_sec
      changedNanoseconds = info.st_ctimespec.tv_nsec
    }
  }

  static func externalItem(at path: String) -> ExternalItem {
    // Reject NUL before passing the path to realpath, which would see only its prefix.
    guard !path.utf8.contains(0) else { return .unsafePath }
    guard path.hasPrefix("/"), let real = OpenByPath.Resolved.realPath(path) else {
      return .unavailable
    }
    var info = stat()
    guard lstat(real, &info) == 0 else { return .unavailable }
    switch info.st_mode & S_IFMT {
    case S_IFDIR: return access(real, X_OK) == 0 ? .directory(real) : .unavailable
    case S_IFREG:
      guard FileManager.default.isExecutableFile(atPath: real) else {
        return access(real, R_OK) == 0 ? .file : .unavailable
      }
      let item = externalExecutable(at: real, identity: FileIdentity(info))
      guard case .executable(_, let editable, _) = item else { return item }
      // A formatting character can be part of a legitimate name. Never offer to run that
      // path, but let a script open in the editor just like other text.
      guard AgentResumeCommand.checkedPath(path) != nil, AgentResumeCommand.checkedPath(real) != nil
      else { return editable ? .file : .unsafePath }
      return item
    default: return .unavailable
    }
  }

  private static func externalExecutable(at path: String, identity: FileIdentity) -> ExternalItem {
    // An execute-only or oversized script can still be opened in the editor, which explains
    // why it can't show it. Otherwise judge the bytes, not the extension.
    func withoutPreview() -> ExternalItem {
      let ext = (path as NSString).pathExtension.lowercased()
      let type = UTType(filenameExtension: ext)
      let editable =
        ext == "command" || type?.conforms(to: .text) == true || type?.conforms(to: .script) == true
      return .executable(path: path, editable: editable, identity: identity)
    }
    guard identity.size <= FileContentLoader.maxBytes else { return withoutPreview() }
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
    guard fd >= 0 else {
      return errno == EACCES || errno == EPERM ? withoutPreview() : .unavailable
    }
    defer { close(fd) }
    var opened = stat()
    guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
      FileIdentity(opened) == identity
    else { return .unavailable }

    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    do {
      let head = try handle.read(upToCount: 8192)
      return .executable(path: path, editable: head?.contains(0) != true, identity: identity)
    } catch {
      return withoutPreview()
    }
  }

  /// What a ⌘-click on `file`, a path that existed when the click resolved it, does.
  static func classify(_ file: TerminalLinkOpener.ResolvedFile) -> TerminalLinkOpener.LocalHit {
    let url = URL(fileURLWithPath: file.path)
    guard let (target, throughAlias) = resolvedFile(url) else { return .revealInFinder(url) }
    // OpenByPath keeps an in-tree symlink's spelling, but the file service can't follow Finder
    // aliases. In that case open the same target whose bytes we inspect.
    let path = throughAlias ? target.path : file.path
    var folder: ObjCBool = false
    _ = FileManager.default.fileExists(atPath: path, isDirectory: &folder)
    if folder.boolValue { return .folder(path) }
    guard isUnshowable(target) else {
      return .file(.init(path: path, line: file.line, column: file.column))
    }
    if let inert = inertFile(target) { return .openInApp(inert) }
    return .revealInFinder(url)
  }

  /// Check the resolved target. Text and images share the size limit.
  private static func isUnshowable(_ url: URL) -> Bool {
    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size > FileContentLoader.maxBytes
    {
      return true
    }
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    let head = (try? handle.read(upToCount: 8192)) ?? Data()
    guard FileDocument.isBinary(head) else { return false }
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return true }
    return FileDocument.DecodedImage.longestSide(of: source) == nil
  }

  /// The file `url` names, links and aliases followed, when its default app only shows it: an
  /// image, audio or video, a PDF or a font, and not executable. Nil for anything else, which
  /// Workroom shows in Finder instead of opening: a ⌘-click names whatever a terminal printed, a
  /// repository's own files included, and opening an app, installer, script or location file
  /// runs it. An allowlist, judged on the file itself, since a link named `logo.png` may lead to
  /// `run.command`, and LaunchServices opens what it leads to.
  static func inertFile(_ url: URL) -> URL? {
    guard let resolved = resolvedFile(url)?.target, !runsCode(atResolvedURL: resolved),
      let type = UTType(filenameExtension: resolved.pathExtension)
    else { return nil }
    let inert: [UTType] = [.image, .audiovisualContent, .pdf, .font]
    return inert.contains(where: { type.conforms(to: $0) }) ? resolved : nil
  }

  /// Whether opening `url` in its default app would run it, links and aliases followed: a folder
  /// (an app is one), an executable, or an app, installer, script or location file by its type.
  /// A file tab's Open with Default App, a deliberate click, is refused only for these.
  static func runsCode(_ url: URL) -> Bool {
    guard let resolved = resolvedFile(url)?.target else { return true }
    return runsCode(atResolvedURL: resolved)
  }

  private static func runsCode(atResolvedURL resolved: URL) -> Bool {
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
  private static func resolvedFile(_ url: URL) -> (target: URL, throughAlias: Bool)? {
    var target = url.resolvingSymlinksInPath()
    var aliases: Set<URL> = []
    // Foundation returns the input URL for a non-alias, nil on failure. No separate stat.
    while let alias = try? URL(
      resolvingAliasFileAt: target, options: [.withoutUI, .withoutMounting])
    {
      if alias == target { return (target, !aliases.isEmpty) }
      guard alias.isFileURL, aliases.insert(target).inserted else { return nil }
      target = alias.resolvingSymlinksInPath()
    }
    return nil
  }
}
