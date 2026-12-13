import AppKit
import UniformTypeIdentifiers

/// Finding what a *path* in a terminal names. A ⌘-click opens a file in a file tab at its
/// `:line[:col]` (#906, `OpenByPath.cmdClick`), and reveals a folder; web URLs open via
/// `NSWorkspace`. Driven by `GhosttySurfaceView`'s ⌘-click (for bare paths) and libghostty's
/// open-URL action; relative paths resolve against the surface's `GHOSTTY_ACTION_PWD`-tracked cwd
/// (see plan CMT-1).
enum TerminalLinkOpener {
  /// Web URL schemes we leave to the browser/mail handler (not treated as file paths).
  private static let passthroughSchemes = [
    "http://", "https://", "ftp://", "ssh://", "git://",
    "mailto:", "tel:", "magnet:", "ipfs://", "ipns://", "gemini://", "gopher://", "news:",
  ]

  /// The filesystem path a link refers to, or nil if it's a URL we don't open ourselves.
  ///
  /// Both ⌘-click entry points funnel through here (the bare word via `resolvesToFile`, the
  /// libghostty link via `resolveLocalFile`), so this is the one place a URL can be kept away from
  /// the filesystem — and it has to be, because a link that reaches `resolveExistingFile` is joined
  /// onto the cwd, and `NSString.appendingPathComponent` collapses `//`. A repo that ships
  /// `HTTPS:/example.com/x.command` would otherwise capture a click on `HTTPS://example.com/x.command`
  /// and hand a local executable to `/usr/bin/open`. Hence the scheme match is case-INSENSITIVE (the
  /// list is lowercase; `HTTPS://` is the same URL), and `looksLikeURL` catches every other scheme —
  /// the list can only ever name the ones we thought of.
  static func filePath(from link: String) -> String? {
    let lower = link.lowercased()
    if passthroughSchemes.contains(where: { lower.hasPrefix($0) }) { return nil }
    if lower.hasPrefix("file:") { return URL(string: link)?.path }
    if looksLikeURL(link) { return nil }
    return link
  }

  /// Does `link` lead with a URL scheme rather than a path? True when it starts `scheme:` and that
  /// colon is **not** followed by a digit.
  ///
  /// The digit is the whole test, because the only legitimate `word:` form in terminal output is a
  /// `:line[:col]` decoration — `user.rb:5`, `Gemfile:12`, `main.go:10:3`. Anything else after the
  /// colon is a URL body, whether it carries an authority (`https://…`, and every scheme the
  /// passthrough list above does not name) or is opaque (`javascript:payload.command`, `data:…`).
  /// Both shapes matter: neither is a path, and letting either through means the link gets joined
  /// onto the cwd, where a repo-controlled file of that exact name captures the click.
  ///
  /// One deliberate loss: a real relative path whose first segment holds a colon not followed by a
  /// digit (`a:b/file.rb`) now reads as a URL. That shape is rare, libghostty's own link regex does
  /// not match it either, and treating it as a path is what reopens the hole.
  static func looksLikeURL(_ link: String) -> Bool {
    link.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:(?![0-9])", options: .regularExpression) != nil
  }

  /// Resolve `path` (absolute, ~-relative, or cwd-relative) to an absolute path. Returns nil for a
  /// relative path when the working directory is unknown — or is itself relative, which is the same
  /// thing: `lastKnownCwd` is whatever OSC 7 reported and is never validated, and an empty or
  /// relative cwd would resolve against the app's own working directory.
  static func absolutePath(for path: String, cwd: String?) -> String? {
    if path.hasPrefix("/") { return path }
    if path.hasPrefix("~") { return (path as NSString).expandingTildeInPath }
    guard let cwd, cwd.hasPrefix("/") else { return nil }
    return (cwd as NSString).appendingPathComponent(path)
  }

  /// An existing file plus any 1-based line/column parsed from a `file:line[:col]` decoration.
  struct ResolvedFile: Equatable, Sendable {
    let path: String
    let line: Int?
    let column: Int?
  }

  // MARK: libghostty entry points (cwd from GHOSTTY_ACTION_PWD — CMT-1)

  /// What a ⌘-clicked path on this Mac is, and so what the click does (#906). Told by
  /// `LocalFiles.classify`, off the main actor.
  enum LocalHit: Equatable, Sendable {
    /// A file a tab shows: it opens in one, at the position its word carried.
    case file(ResolvedFile)
    /// A file a tab can't show (not text, or over 8 MB) whose default app only shows it: opened
    /// there. The URL is the file links lead to, which is what LaunchServices opens.
    case openInApp(URL)
    /// A file a tab can't show that its default app might run: shown in Finder.
    case revealInFinder(URL)
    case folder(String)
  }

  /// The file a ⌘-click on `words` opens: the first that resolves, probing no further.
  static func cmdClickFile(_ words: [String], cwd: String?) -> ResolvedFile? {
    for word in words {
      if let resolved = resolveExistingFile(word, cwd: cwd) { return resolved }
    }
    return nil
  }

  /// How many rows above and below the clicked word `wrappedPathCandidates` looks at. The ⌘-hover
  /// runs it on every mouse move, so a wall of one-word rows must stay cheap.
  static let wrappedPathRowLimit = 10

  /// What a ⌘-clicked `word` may be part of when a program broke a long path over rows itself
  /// (#788), longest first, ending with `word` alone. The caller opens the first one that is a file.
  ///
  /// libghostty's word already crosses a row the terminal wrapped, but a TUI such as Claude Code or
  /// Codex breaks its own lines at the pane's width, often mid-word, and indents the continuation.
  /// The rows carry no wrap flag, so the word is one row's piece. When `word` ends its row
  /// (`endsRow`), the first word of the row below may continue it, and so on down while each piece
  /// is all of its row; `startsRow` is the same upwards. `rowsAbove` and `rowsBelow` are nearest
  /// first. Every join is only a guess, which the caller settles by asking whether it is a file.
  static func wrappedPathCandidates(
    word: String, startsRow: Bool, endsRow: Bool, rowsAbove: [String], rowsBelow: [String]
  ) -> [String] {
    /// The pieces that may continue `word` through `rows`: `piece` of each row, until a row that
    /// holds more than its piece, or nothing.
    func pieces(_ rows: [String], _ piece: ([Substring]) -> Substring?) -> [String] {
      var result: [String] = []
      for row in rows.prefix(wrappedPathRowLimit) {
        let words = row.split(whereSeparator: \.isWhitespace)
        guard let next = piece(words) else { break }
        result.append(String(next))
        if words.count > 1 { break }
      }
      return result
    }
    let above = startsRow ? pieces(rowsAbove, \.last) : []
    let below = endsRow ? pieces(rowsBelow, \.first) : []
    var joins: [String] = []
    for up in 0...above.count {
      for down in 0...below.count {
        joins.append(
          above.prefix(up).reversed().joined() + word + below.prefix(down).joined())
      }
    }
    // Stable, so of two joins as long, the one reaching further down comes first.
    return joins.enumerated().sorted {
      ($0.element.count, $1.offset) > ($1.element.count, $0.offset)
    }.map(\.element)
  }

  /// Does `word` resolve to an existing file? Drives the ⌘-hover pointing-hand cursor affordance.
  static func resolvesToFile(_ word: String, cwd: String?) -> Bool {
    resolveExistingFile(word, cwd: cwd) != nil
  }

  // MARK: Remote panes (#254, C7)

  /// The workroom-relative files a remote pane's ⌘-clicked `word` could name, in the order to probe
  /// them on the host. `cwd` and `root` are paths on the HOST: the pane's working directory as its
  /// daemon reports it, and the workroom's root. Nothing here touches this Mac's filesystem, which
  /// is the point (C7): on this Mac the same path is another file, or none.
  ///
  /// A candidate outside `root` is dropped, because the host's file service reads only under the
  /// workroom's root. So is a `~` path: `~` is this Mac's home, not the host's. A link that names a
  /// URL rather than a path gives none, through the same `filePath(from:)` a local pane uses.
  static func remoteCandidates(for word: String, cwd: String?, root: String) -> [PathCandidate] {
    remoteHostPaths(for: word, cwd: cwd, root: root).compactMap(\.inRoot)
  }

  /// A path a remote pane's ⌘-clicked word could name on the host (#906): absolute, with `.` and
  /// `..` taken lexically, and the position its word carried. `inRoot` is the same path as
  /// `remoteCandidates` gives it when it is in the workroom, which the host resolves through any
  /// symlink (#327); a path outside it is any file on the host (ADR 0091).
  struct HostPath: Equatable {
    let path: String
    let line: Int?
    let column: Int?
    var inRoot: PathCandidate?
    /// The absolute path as written, `..` and all, when a `..` in the word follows a folder it
    /// names: that folder may be a link, so the host takes the `..` where it leads, as the program
    /// that printed it did. Nil when `path` is the same on any host.
    var written: String?
  }

  /// The paths a remote pane's ⌘-clicked `word` could name on the host, in the order to probe
  /// them. `cwd` and `root` are paths on the HOST, as for `remoteCandidates`. A `~` path gives none:
  /// `~` is this Mac's home, not the host's.
  static func remoteHostPaths(for word: String, cwd: String?, root: String) -> [HostPath] {
    guard let path = filePath(from: word), root.hasPrefix("/") else { return [] }
    // Split into components, never through `URL`: Foundation decomposes Unicode filenames
    // (`é` → `e` + U+0301), which a Linux host reads as another name. Empty and `.` components
    // go, which also absorbs a trailing or doubled slash.
    func parts(_ path: String) -> [Substring] {
      path.split(separator: "/").filter { $0 != "." }
    }
    let rootParts = parts(root)
    let baseParts = cwd.flatMap { $0.hasPrefix("/") ? parts($0) : nil } ?? rootParts
    var seen = Set<String>()
    return pathCandidates(from: path).compactMap { candidate in
      guard !candidate.path.hasPrefix("~") else { return nil }
      let joined =
        candidate.path.hasPrefix("/") ? parts(candidate.path) : baseParts + parts(candidate.path)
      // `..` is resolved here, lexically, for the containment check and for a daemon that
      // predates resolving. `link/../file.rb` names the file beside the link's TARGET, which only
      // the host knows (#327), so a `..` that stays inside the workroom as written also goes to
      // the host, as `onHost`. `read` itself never gets a `..`: the daemon refuses one there
      // before it opens anything (`vcs::relative`).
      var resolved: [Substring] = []
      for part in joined {
        if part == ".." { _ = resolved.popLast() } else { resolved.append(part) }
      }
      let absolute = "/" + resolved.joined(separator: "/")
      guard seen.insert(absolute).inserted else { return nil }
      var hostPath = HostPath(path: absolute, line: candidate.line, column: candidate.column)
      var named = 0
      for part in parts(candidate.path) {
        if part != ".." {
          named += 1
        } else if named > 0 {
          hostPath.written = "/" + joined.joined(separator: "/")
          break
        }
      }
      guard resolved.count > rootParts.count, resolved.starts(with: rootParts) else {
        return hostPath
      }
      let relative = resolved.dropFirst(rootParts.count).joined(separator: "/")
      var onHost: String?
      if joined.starts(with: rootParts) {
        let written = joined.dropFirst(rootParts.count)
        var depth = 0
        for part in written {
          depth += part == ".." ? -1 : 1
          if depth < 0 { break }
        }
        if depth >= 0, written.contains("..") { onHost = written.joined(separator: "/") }
      }
      hostPath.inRoot = PathCandidate(
        path: relative, line: candidate.line, column: candidate.column, onHost: onHost)
      return hostPath
    }
  }

  /// Whether a remote pane's ⌘-hover cursor and ⌘-click gate pass `word` (#254), decided without
  /// the host: it names a path on the host (`remoteHostPaths`, in the workroom or not, #906) and
  /// looks like a path,
  /// with a `/`, a `name.ext` (a dotfile such as `.env` counts) or a `:line`. The click then asks
  /// the host. The costs: a path-shaped word with no file behind it shows the hand and its click
  /// opens nothing, and a bare name with none of the three (`Gemfile`) isn't clickable in a remote
  /// pane.
  static func looksLikeRemotePath(_ word: String, cwd: String?, root: String) -> Bool {
    guard let path = filePath(from: word),
      !remoteHostPaths(for: word, cwd: cwd, root: root).isEmpty
    else { return false }
    return path.contains("/")
      || path.range(of: "(^|[A-Za-z0-9_-])\\.[A-Za-z0-9]", options: .regularExpression) != nil
      || path.range(of: ":[0-9]", options: .regularExpression) != nil
  }

  /// The text of an open-URL link to resolve as a path in a remote pane: a `file:` URL's path, else
  /// the link as written. Only after `isSystemHandledURL` has turned it down, as locally.
  static func remoteLink(from url: URL) -> String {
    if url.isFileURL { return url.path }
    let link = url.absoluteString
    return link.removingPercentEncoding ?? link
  }

  /// Does an installed app actually claim `url`'s scheme (`https:`, `mailto:`, `vscode:`, …)?
  ///
  /// Only then may it reach `NSWorkspace.open`; everything else is a silent no-op. libghostty's link
  /// regex reports plenty of text that isn't an openable link — a Rails backtrace frame
  /// (`hue/app/views/…/show.rb:1:in`), a bare URL *path* (`/rails/active_storage/disk/…`), a bare
  /// `file:line` whose "scheme" is really a filename (`user.rb:5`) — and once that text fails to
  /// resolve on disk, handing it to LaunchServices raises a modal Finder alert ("The application
  /// can't be opened. -50") instead of doing nothing. Asking LaunchServices whether anything claims
  /// the scheme is the same question the alert answers, minus the alert. `file:` is excluded outright
  /// — it is a local file, which `resolveLocalFile` owns.
  ///
  /// This is a dispatch test, not a trust decision: LaunchServices reports the *default handler*, it
  /// does not vet the URL. An action-bearing scheme (`shortcuts://run-shortcut?…`) still reaches its
  /// app with the link's own parameters, exactly as it did before this predicate existed.
  static func isSystemHandledURL(_ url: URL) -> Bool {
    guard url.scheme != nil, !url.isFileURL else { return false }
    return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
  }

  /// Resolve `word` (absolute, ~-relative, or cwd-relative) to an existing, non-passthrough file.
  /// Probes the literal first, then each decoration-stripped candidate (see `pathCandidates`),
  /// returning the first that exists on disk along with any line/column its candidate carried.
  private static func resolveExistingFile(_ word: String, cwd: String?) -> ResolvedFile? {
    guard let path = filePath(from: word) else { return nil }
    for candidate in pathCandidates(from: path) {
      // Tilde expansion can leave an unknown user's path relative.
      if let abs = absolutePath(for: candidate.path, cwd: cwd), abs.hasPrefix("/"),
        FileManager.default.fileExists(atPath: abs)
      {
        return ResolvedFile(path: abs, line: candidate.line, column: candidate.column)
      }
    }
    return nil
  }

  /// A file-path candidate to probe, carrying any line/column parsed from a stripped `:line[:col]`.
  struct PathCandidate: Equatable {
    let path: String
    let line: Int?
    let column: Int?
    /// A remote candidate written with a `..` (#327): the workroom-relative path with the `..`
    /// still in it, for the host to resolve through any symlink before it. `path` is the same
    /// path resolved here, lexically, for a daemon that predates resolving.
    var onHost: String? = nil
  }

  /// Candidate file paths to probe for `path`, in priority order: the literal first, then with the
  /// "decorations" terminals routinely render onto a path stripped — a trailing `.` (sentence
  /// punctuation that ran up against the path) and/or a `:line`/`:line:col` suffix (compiler- and
  /// Rails-style). The candidate whose suffix was stripped carries the parsed line/column so the
  /// file tab can seek there. Probing the literal first means a file legitimately named with a `:` or
  /// a trailing `.` still resolves before those characters are treated as decoration.
  static func pathCandidates(from path: String) -> [PathCandidate] {
    let position = lineColumn(in: path)
    var seen = Set<String>()
    var result: [PathCandidate] = []
    func add(_ candidatePath: String, line: Int?, column: Int?) {
      guard !candidatePath.isEmpty, seen.insert(candidatePath).inserted else { return }
      result.append(PathCandidate(path: candidatePath, line: line, column: column))
    }
    add(path, line: nil, column: nil)  // literal, undecorated
    add(position.bare, line: position.line, column: position.column)  // :line[:col] stripped
    add(strippingTrailingDots(path), line: nil, column: nil)  // trailing "." stripped
    add(strippingTrailingDots(position.bare), line: position.line, column: position.column)
    return result
  }

  /// Parse a trailing `file:line[:col]` suffix into the bare path plus 1-based line/column: split at
  /// the first `:` followed by a digit, then read the line digits and an optional `:col`. Anything
  /// past the line number that isn't `:<digits>` is ignored (e.g. Rails' `file:line:in '...'`
  /// backtraces). Returns `(path, nil, nil)` when there's no such suffix.
  private static func lineColumn(in path: String) -> (bare: String, line: Int?, column: Int?) {
    guard let colon = path.range(of: ":[0-9]", options: .regularExpression) else {
      return (path, nil, nil)
    }
    let bare = String(path[..<colon.lowerBound])
    let after = path[path.index(after: colon.lowerBound)...]  // starts at the first digit
    let lineDigits = after.prefix { $0.isASCII && $0.isNumber }
    var column: Int?
    let remainder = after.dropFirst(lineDigits.count)
    if remainder.hasPrefix(":") {
      column = Int(remainder.dropFirst().prefix { $0.isASCII && $0.isNumber })
    }
    return (bare, Int(lineDigits), column)
  }

  /// Drop any trailing `.` characters (sentence punctuation that ran up against the path).
  private static func strippingTrailingDots(_ path: String) -> String {
    var result = path
    while result.hasSuffix(".") { result.removeLast() }
    return result
  }

  /// A resolved local file from a libghostty open-URL, or nil when the link is a URL rather than a
  /// path.
  ///
  /// Two filters stand between a link and the filesystem, and `URL.scheme` is deliberately not one of
  /// them: a bare `file:line` decoration parses *as* a scheme, because a filename is a legal scheme
  /// name (`URL(string: "user.rb:5")?.scheme == "user.rb"`, likewise `main.go:10:3`, `Gemfile:12`).
  /// Rejecting on `URL.scheme != nil` wrote every link of that shape off as a web URL and resolved
  /// nothing, so ⌘-clicking it opened nothing.
  ///
  /// What does filter, in order:
  ///   1. `handleOpenURL` runs `isSystemHandledURL` first, so a scheme an installed app claims never
  ///      arrives here at all.
  ///   2. `filePath(from:)`, inside `resolveExistingFile`, rejects the passthrough schemes and
  ///      anything else that leads with a scheme — see there for why that is the load-bearing one.
  ///
  /// The `file:` branch requires an ABSOLUTE path: `URL(string: "file:-b")?.path` is `"-b"`, which
  /// would otherwise be probed against the app's own process cwd (`/` under Finder, the repo under
  /// `make app-run` — so which file opens depends on how the app was launched) and then handed to
  /// `/usr/bin/open` as its `-b` flag rather than as a filename.
  static func resolveLocalFile(from url: URL, cwd: String?) -> ResolvedFile? {
    if url.isFileURL {
      let path = url.path
      guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
      return ResolvedFile(path: path, line: nil, column: nil)
    }
    let link = url.absoluteString
    return resolveExistingFile(link.removingPercentEncoding ?? link, cwd: cwd)
  }

}
