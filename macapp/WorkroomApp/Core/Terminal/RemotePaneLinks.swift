import AppKit
import WorkroomDomain
import WorkroomVCS

/// ⌘-click in a remote pane resolves on the HOST (#254, C7): against the shell's directory there, as
/// its daemon reports it (`hostCwd`), and through the host's file service. Any file or folder on the
/// host can be named (#906, ADR 0091), in the workroom or not; what it opens is `OpenByPath`'s. Web
/// URLs still go to this Mac's browser. The click itself arrives as `.cmdClickFile`, which
/// `TerminalPanes` sends to `open`.
///
/// The ⌘-hover cursor is also the ⌘-click's gate (`GhosttySurfaceView.mouseDown`), and it is
/// synchronous, so it can't ask the host. It decides from the word alone
/// (`TerminalLinkOpener.looksLikeRemotePath`), and the click asks the host. Gating on a cache
/// of the host's answers regressed on every review of #254: it lost the click made straight
/// after pressing ⌘, took every click during an outage, and let hung probes pile up.
@MainActor
final class RemotePaneLinks {
  /// What a ⌘-click found on the host.
  enum Hit: Equatable {
    /// A file, its absolute path on the host, with the position its word carried.
    case file(path: String, line: Int?, column: Int?)
    /// A folder, its absolute path on the host; `relative` is its path in the workroom's working
    /// tree ("" for the tree itself), nil outside it or inside a `.git` folder.
    case folder(path: String, relative: String?)
  }

  private let access: TerminalTabAccess
  /// Opens what a click found, from the pane that asked.
  private let opened: @MainActor (Hit, TerminalTab.ID, TerminalTarget) -> Void

  /// How a remote pane reaches its host's files: through the router, which connects the host, since
  /// only a click asks and a click is a deliberate act. Swapped by tests.
  var remoteFiles: (RepositoryLocation) async throws -> FileProviding = {
    try await RepositoryRouter.shared.files(for: $0)
  }

  /// Each workroom's click in flight. The host can take seconds to answer (a reconnect, then a
  /// probe per candidate), so a newer click replaces the one before it: a slow answer must not
  /// open a file after a faster one, or open a tab in a workroom that has gone.
  private var opens: [TerminalTarget.ID: Task<Void, Never>] = [:]

  init(
    access: TerminalTabAccess,
    opened: @escaping @MainActor (Hit, TerminalTab.ID, TerminalTarget) -> Void
  ) {
    self.access = access
    self.opened = opened
  }

  /// Point a remote pane's ⌘-hover and link opening at its host.
  func wire(_ view: GhosttySurfaceView, tab tabID: TerminalTab.ID, target: TerminalTarget) {
    view.resolveCmdHoverFile = { [weak self] word in
      TerminalLinkOpener.looksLikeRemotePath(
        word, cwd: self?.hostCwd(of: tabID, in: target.id), root: target.path)
    }
    view.onOpenURL = { [weak self] url in
      if TerminalLinkOpener.isSystemHandledURL(url) {
        NSWorkspace.shared.open(url)
      } else {
        self?.open([TerminalLinkOpener.remoteLink(from: url)], tab: tabID, target: target)
      }
      return true
    }
  }

  private func hostCwd(of tabID: TerminalTab.ID, in target: TerminalTarget.ID) -> String? {
    access.state(tabID, target)?.hostCwd
  }

  /// A ⌘-click from the pane `tabID`: the clicked word's wrapped-path joins, best first (#788).
  /// The ones that look like a path here, as the ⌘-hover judged them, go to the host.
  func openCmdClick(_ words: [String], tab tabID: TerminalTab.ID, target: TerminalTarget) {
    let cwd = hostCwd(of: tabID, in: target.id)
    let paths = words.filter {
      TerminalLinkOpener.looksLikeRemotePath($0, cwd: cwd, root: target.path)
    }
    guard !paths.isEmpty else { return }
    open(paths, tab: tabID, target: target)
  }

  /// Open the first of `words` that names a file or folder on the host, from the pane `tabID`.
  /// Nothing there does nothing.
  func open(_ words: [String], tab tabID: TerminalTab.ID, target: TerminalTarget) {
    let cwd = hostCwd(of: tabID, in: target.id)
    opens[target.id]?.cancel()
    opens[target.id] = Task { [weak self] in
      guard let self else { return }
      let hit = await self.remoteHit(words, cwd: cwd, target: target)
      guard !Task.isCancelled else { return }
      self.opens[target.id] = nil
      guard let hit else {
        // As a local pane does: a dropped click is otherwise indistinguishable from a broken app.
        NSLog("Workroom: nothing on the host for terminal link %@", words.last ?? "")
        return
      }
      // The pane that asked may have closed while the host answered. Tab IDs are never reused,
      // so a reopened workroom doesn't revive it. A terminal tab stays one, so it has a state
      // for as long as it is held.
      guard self.access.state(tabID, target.id) != nil else { return }
      self.opened(hit, tabID, target)
    }
  }

  /// The first of `words`' candidates that is a file in the workroom, as a workroom-relative
  /// path, or nil. `remoteHit`, for the callers that ask only that.
  func remoteFile(_ words: [String], cwd: String?, target: TerminalTarget) async
    -> TerminalLinkOpener.PathCandidate?
  {
    guard
      case .file(let path, let line, let column)? = await remoteHit(
        words, cwd: cwd, target: target),
      let relative = OpenByPath.treeRelative(path, in: target), !relative.isEmpty
    else { return nil }
    return TerminalLinkOpener.PathCandidate(path: relative, line: line, column: column)
  }

  /// The first of `words`' candidates that is a file or folder on the host, or nil. Each is asked
  /// with the file service's `stat`: through the workroom's root for a path in it, resolved on the
  /// host first when written with a `..` (#327, so `link/../file.rb` is the file beside the link's
  /// target); through its own folder for any other.
  func remoteHit(_ words: [String], cwd: String?, target: TerminalTarget) async -> Hit? {
    guard let location = target.remoteLocation, let host = target.remoteHost else { return nil }
    var probed = Set<String>()
    let candidates = words.flatMap {
      TerminalLinkOpener.remoteHostPaths(for: $0, cwd: cwd, root: target.path)
    }.filter { probed.insert($0.inRoot?.onHost ?? $0.written ?? $0.path).inserted }
    guard !candidates.isEmpty, let files = try? await remoteFiles(location) else { return nil }
    let root = OpenByPathOwner.trimmed(target.path)
    for candidate in candidates {
      do {
        if candidate.path == root { return .folder(path: root, relative: "") }
        guard let inRoot = candidate.inRoot else {
          var outside = candidate
          if let written = candidate.written {
            guard let path = try await physical(written, host: host) else { continue }
            outside = .init(path: path, line: candidate.line, column: candidate.column)
          }
          if let hit = try await outsideHit(outside, host: host) { return hit }
          continue
        }
        var path = inRoot.path
        if let onHost = inRoot.onHost {
          do {
            path = try await files.resolve(path: onHost)
          } catch FileServiceError.failed(let message)
            where message == DaemonFileProvider.unknownMethod
          {
            // A daemon from before `resolve`: probe the lexical path, as every daemon did before
            // #327. Any other failure (busy, unreadable, a loop) skips the candidate below, since
            // the lexical path is the wrong file whenever the host's answer would differ.
          } catch FileServiceError.failed(let message)
            where message.hasPrefix(DaemonFileProvider.resolveTimedOut)
            || message == DaemonFileProvider.resolveWalksBusy
          {
            // The path walk hung on a mount, or earlier ones still are (#334). The other
            // candidates would resolve the same prefix or open through the same link, so nothing
            // more in this click goes to the host.
            NSLog("Workroom: resolving %@ on the host: %@", onHost, message)
            return nil
          }
        }
        let absolute = root == "/" ? "/" + path : root + "/" + path
        switch try await files.stat(path: path) {
        case .file(_, let real):
          // A file tab reads within its tree: a link that leads out of it opens by where it
          // leads, as a file opened by path.
          var leadsOut = real.map { !Self.holds(root, $0) }
          // A root reached through a link of its own holds its files under where it leads.
          if leadsOut == true, let real, let realRoot = try await realPath(of: root, host: host) {
            leadsOut = !Self.holds(realRoot, real)
          }
          return .file(
            path: leadsOut == true ? real ?? absolute : absolute, line: candidate.line,
            column: candidate.column)
        case .directory:
          return .folder(path: absolute, relative: OpenByPath.treeRelative(absolute, in: target))
        case .missing:
          continue
        }
      } catch FileServiceError.failed(let message)
        where message.hasPrefix(DaemonFileProvider.readOpenTimedOut)
        || message == DaemonFileProvider.filesystemOperationsBusy
      {
        // Another candidate could open through the same hung mount, so don't spend another
        // deadline or leave another filesystem worker behind for this click.
        NSLog("Workroom: opening %@ on the host: %@", candidate.path, message)
        return nil
      } catch is FileServiceError {
        // About this path: missing, refused, or an error reading it (too long, not a directory
        // on the way). The next candidate, `file.rb` from `file.rb:12`, may still be there. A
        // daemon turning reads away as busy lands here too, and costs only the remaining probes.
        continue
      } catch {
        // The host or its connection, not the candidate: the next one would fail the same way.
        NSLog("Workroom: probing the host for %@: %@", candidate.path, "\(error)")
        return nil
      }
    }
    return nil
  }

  /// Whether folder `root` holds `path`, both absolute.
  static func holds(_ root: String, _ path: String) -> Bool {
    path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
  }

  /// Where folder `path` on `host` really is, asked of its parent; nil when the daemon says it
  /// can't be told (a parent that can't be searched), which leaves the file it was asked for to
  /// open by where it leads. A hung mount, a busy daemon or a lost connection throws, and ends
  /// the click as any other probe's does.
  private func realPath(of path: String, host: UUID) async throws -> String? {
    let parent = (path as NSString).deletingLastPathComponent
    let name = (path as NSString).lastPathComponent
    guard !name.isEmpty, path != "/",
      let location = try? RepositoryLocation.remote(host: host, path: parent)
    else { return nil }
    do {
      guard case .directory(let real) = try await remoteFiles(location).stat(path: name) else {
        return nil
      }
      return real
    } catch FileServiceError.failed(let message)
      where message.hasPrefix(DaemonFileProvider.readOpenTimedOut)
      || message == DaemonFileProvider.filesystemOperationsBusy
    {
      throw FileServiceError.failed(message)
    } catch is FileServiceError {
      return nil
    }
  }

  /// Absolute path `written` with each `..` taken where the folder before it really is on `host`,
  /// links followed, as the kernel takes it; nil when that folder isn't one there. A hung mount, a
  /// busy daemon or a lost connection throws, as `realPath`'s does.
  private func physical(_ written: String, host: UUID) async throws -> String? {
    var folders: [Substring] = []
    for part in written.split(separator: "/") where part != "." {
      guard part == ".." else {
        folders.append(part)
        continue
      }
      guard !folders.isEmpty else { continue }
      guard let real = try await realPath(of: "/" + folders.joined(separator: "/"), host: host)
      else { return nil }
      folders = Array(real.split(separator: "/").dropLast())
    }
    return "/" + folders.joined(separator: "/")
  }

  /// What `candidate`, a path outside the workroom, is on `host`: asked of its own folder there.
  private func outsideHit(_ candidate: TerminalLinkOpener.HostPath, host: UUID) async throws
    -> Hit?
  {
    let folder = (candidate.path as NSString).deletingLastPathComponent
    let name = (candidate.path as NSString).lastPathComponent
    guard !name.isEmpty, candidate.path != "/",
      let location = try? RepositoryLocation.remote(host: host, path: folder)
    else { return nil }
    switch try await remoteFiles(location).stat(path: name) {
    case .file(_, let real):
      // By where it leads, which a by-path tab (rooted at its folder) can read.
      return .file(path: real ?? candidate.path, line: candidate.line, column: candidate.column)
    case .directory: return .folder(path: candidate.path, relative: nil)
    case .missing: return nil
    }
  }
}
