import Defaults
import DesignSystem
import EditorRules
import SwiftUI
import SyntaxHighlighting
import TextEngine
import WorkroomVCS

/// A file tab: a working-tree file, shown in a content tab when a file is picked in the
/// inspector's Files section. Shows all of it, up to 8 MB, in the text engine with line numbers
/// (`FileTextView`), coloured by the same tree-sitter grammars the diff viewer uses (#895), and
/// edits it: the text is the file's `FileDocument`, shared by every tab of the file, which ⌘S
/// saves (#896). A file Workroom won't write is read-only. Binary / too-large / unreadable files
/// show a placeholder instead.
struct PlainFileViewer: View {
  let descriptor: FileDescriptor
  /// The workroom directory the repo-relative `descriptor.path` resolves against.
  let directory: String
  /// Where the file is read when it isn't a path on this Mac: a remote workroom's location on its
  /// host (#253). nil resolves `directory` locally.
  var repositoryLocation: RepositoryLocation? = nil
  /// The name of the host a remote file is on, for the placeholder of a file it can't show.
  var hostName: String? = nil
  /// Whether this pane holds focus — only the focused file viewer feeds the find model and shows the
  /// find bar / match highlights (the model is shared, since only one pane searches at a time).
  var isFocused: Bool = true
  /// This tab's Markdown source/preview override, driven by the tab toolbar's Source/Preview switch
  /// (`TerminalTab.markdownPreviewOverride`). `nil` ⇒ the default (Markdown opens rendered). Ignored
  /// for non-Markdown files, which are always source. Mirrors `DiffViewer.viewModeOverride`.
  var previewOverride: Bool?
  /// This tab's zoom, in points over Settings ▸ Editor's size (`TerminalTab.fileZoom`, ⌘+ / ⌘-).
  var zoom: Double = 0
  /// This tab's View ▸ Soft Wrap; nil follows Settings ▸ Editor (`TerminalTab.softWrapOverride`).
  var softWrapOverride: Bool?
  /// Where the caret goes once the text shows (`TerminalTab.fileReveal`), and who hears it is
  /// there.
  var reveal: FileReveal? = nil
  var onRevealPlaced: ((FileReveal) -> Void)? = nil
  /// Whether the text takes the keyboard once it shows (`TerminalTab.takesKeyboard`), and who
  /// hears it has. It waits while the file loads.
  var takesKeyboard = false
  var onKeyboardTaken: (() -> Void)? = nil
  /// The shared in-file find state (owned by `AppStore`). The focused viewer feeds it its text.
  @ObservedObject var find: FileFindModel
  /// Called when the file's buffer is edited, here or in another tab of it: keeps a preview tab
  /// open (#896).
  var onEdit: (() -> Void)? = nil
  /// Changed on disk's Compare: opens, or focuses, the tab comparing the file with the buffer (#897).
  var onCompare: (() -> Void)? = nil
  /// Deleted on disk's Close Tab: closes this tab as its close button does.
  var onCloseTab: (() -> Void)? = nil
  /// The buffers of every file tab (#896).
  var documents: FileDocuments = .shared
  let tabID: UUID
  let fileImage: FileImageState?

  // Settings ▸ Editor: read in `body`, so a change there redraws the text at once.
  @Default(.editorFontFamily) private var editorFamily
  @Default(.editorFontSize) private var editorSize
  @Default(.editorLineHeight) private var editorLineHeight
  @Default(.editorCaretShape) private var editorCaretShape
  @Default(.editorCaretBlinks) private var editorCaretBlinks
  @Default(.editorSoftWrap) private var editorSoftWrap
  @Default(.editorIndentStyle) private var editorIndentStyle
  @Default(.editorIndentWidth) private var editorIndentWidth
  @Default(.editorTabWidth) private var editorTabWidth

  /// Whether the Markdown preview has painted its first render. Until `__render` has run and WebKit
  /// has painted, the `WKWebView` is an empty rectangle, so the preview covers it with a themed panel.
  @State private var previewRendered = false
  /// Whether opening an unshowable file in its default app would run it, by file (#906).
  @State private var runsCode: [URL: Bool] = [:]
  @Environment(\.themeTokens) private var tokens
  /// The theme's apply count, which keys the highlight and the Markdown render: a re-apply of the
  /// same theme still recolours them.
  private var themeGeneration: Int { ThemeService.shared.generation }

  /// Whether this file is Markdown (preview mode is offered only then).
  private var isMarkdown: Bool { PlainFileViewer.isMarkdown(descriptor.path) }
  /// Rendered preview vs. source. Markdown defaults to preview; the tab toolbar's switch overrides it
  /// via `previewOverride`. Non-Markdown files are always source.
  private var showingPreview: Bool { isMarkdown && (previewOverride ?? markdownOpensPreview) }
  /// Settings ▸ Editor: whether Markdown opens rendered, where the tab hasn't chosen.
  @Default(.markdownOpensPreview) private var markdownOpensPreview

  /// Whether the file at `path` is Markdown — the one file kind that offers a rendered preview. Shared
  /// with the tab strip so its Source/Preview switch appears for exactly these tabs.
  nonisolated static func isMarkdown(_ path: String) -> Bool {
    SyntaxLanguage.grammar(forPath: path) == .markdown
  }

  /// The script approval sheet's code font (`ScriptCodeView`). A file tab draws in Settings ▸
  /// Editor's.
  static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

  /// Settings ▸ Editor as it stands.
  private var editor: EditorTypography {
    EditorTypography(
      family: editorFamily, size: editorSize, lineHeight: editorLineHeight,
      caretShape: editorCaretShape, caretBlinks: editorCaretBlinks, softWrap: editorSoftWrap)
  }

  /// How the file indents (#900): its `.editorconfig`, else Settings ▸ Editor where fixed, else
  /// its own lines, else its language (ADR 0091). A change in Settings applies at once.
  private func indentation(_ document: FileDocument) -> TextIndentation {
    EditorRulesResolver.indentation(
      path: descriptor.path, config: document.editorConfig,
      settings: EditorSettings(
        indentStyle: editorIndentStyle, indentWidth: editorIndentWidth, tabWidth: editorTabWidth,
        trimTrailingWhitespace: false, insertFinalNewline: false),
      detected: document.detectedIndent
    ).textIndentation
  }

  /// The comment markers Toggle Comment uses: the file's grammar's (by name or shebang), else
  /// those its name says (JSON with comments, coloured as JSON, which has none).
  private func commentStyle(_ document: FileDocument) -> CommentStyle? {
    let syntax =
      document.grammar.flatMap(\.commentSyntax)
      ?? SyntaxLanguage.commentSyntax(forPath: descriptor.path)
    return syntax.map { syntax in
      var style = CommentStyle(line: syntax.line)
      style.blockStart = syntax.blockStart
      style.blockEnd = syntax.blockEnd
      return style
    }
  }

  /// The disk bar the buffer shows (#897): none while it is in step with its file.
  private func diskBarKind(_ document: FileDocument) -> FileDiskBar.Kind? {
    switch document.disk {
    case .inStep: nil
    case .changed: .changed(isText: document.diskText != nil)
    case .deleted: .deleted
    }
  }

  var body: some View {
    let document = self.document
    VStack(spacing: 0) {
      if case .readOnly(.notUTF8) = document.access, document.status == .ready {
        FileNotUTF8Bar()
      }
      if let failure = document.saveFailure {
        FileSaveFailureBar(
          failure: failure, isSaving: document.isSaving,
          onRetry: { document.save() }, onClose: { document.dismissSaveFailure() })
      }
      if let kind = diskBarKind(document) {
        FileDiskBar(
          kind: kind, isSaving: document.isSaving, announces: isFocused,
          onCompare: { onCompare?() }, onKeepMine: { document.keepMine() },
          onReload: { document.reloadFromDisk() }, onSave: { document.save() },
          onCloseTab: { onCloseTab?() })
      }
      content(for: document)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Find bar (source mode only — preview has no in-text find), top-trailing over a focused
        // pane.
        .overlay(alignment: .topTrailing) {
          if isFocused && !showingPreview && document.image == nil { FileFindBar(model: find) }
        }
    }
    .background(ThemeFill.background)
    // Keyed on the buffer itself, not only its file: a clean buffer let go while a Markdown
    // preview showed it comes back as a new one, which has to be read (#896).
    .task(id: ObjectIdentifier(document)) {
      previewRendered = false  // a new file means a new render to wait for
      // Read again each time the tab shows: a clean buffer takes what is on disk now.
      await document.read()
    }
    // Focus can move during read(). Only the viewer focused now may supply the shared search.
    // A newly loaded file scrolls to its first hit; an edit keeps the caret in view.
    .onChange(of: isFocused ? FindSource(document) : nil, initial: true) { old, new in
      guard let new else { return }
      // SwiftUI supplies equal values on initial appearance.
      if old == new || old?.id != new.id || old?.ready != new.ready {
        find.setSource(document: document, key: new.id)
      } else if find.isOpen {
        find.updateSource(document: document, key: new.id)
      }
    }
    // Any change to the buffer, here or in another tab of the file, keeps a preview tab open
    // (#896).
    .onChange(of: document.edits) { _, _ in onEdit?() }
    .onChange(of: document.showsSaving) { _, showing in
      if showing, isFocused { AccessibilityNotification.Announcement("Saving…").post() }
    }
    // Toggling Source/Preview swaps which branch of `fileBody` exists, so returning to Preview
    // builds a new preview, which has a render to wait for — the loader has to come back with it.
    .onChange(of: showingPreview) { _, preview in if preview { previewRendered = false } }
    .alert(
      "“\((descriptor.path as NSString).lastPathComponent)” changed on disk since you opened it.",
      isPresented: conflictShown
    ) {
      Button("Overwrite", role: .destructive) {
        if let disk = document.conflict { document.save(overwriting: disk) }
      }
      Button("Cancel", role: .cancel) { document.dismissConflict() }
        .keyboardShortcut(.defaultAction)
    } message: {
      Text("Overwrite it with your changes, or cancel and keep editing.")
    }
  }

  /// The file this viewer names.
  private var fileKey: FileDocuments.Key {
    FileDocuments.Key(directory: directory, path: descriptor.path, location: repositoryLocation)
  }

  /// The file's buffer, shared by every tab of it.
  private var document: FileDocument { documents.document(for: fileKey) }

  /// The "changed on disk" sheet shows on the focused tab of the buffer only, and not while a
  /// close asks about it, which shows its own.
  private var conflictShown: Binding<Bool> {
    Binding(
      get: { isFocused && !document.isClosing && document.conflict != nil },
      set: { if !$0 { document.dismissConflict() } })
  }

  private struct FindSource: Equatable {
    let id: ObjectIdentifier
    let ready: Bool
    let revision: Int

    @MainActor init(_ document: FileDocument) {
      id = ObjectIdentifier(document)
      ready = document.status == .ready
      revision = document.revision
    }
  }

  // MARK: Body

  @ViewBuilder private func content(for document: FileDocument) -> some View {
    switch document.status {
    case .loading:
      centered { ProgressView().controlSize(.small) }
    case .ready:
      fileBody(document)
    case .binary:
      if let image = document.image, let fileImage {
        FileImageViewer(
          document: document, image: image, title: (descriptor.path as NSString).lastPathComponent,
          tabID: tabID, controls: fileImage.controls
        )
        .id(ObjectIdentifier(document))
      } else {
        unshowable("Binary file", detail: "Workroom can't show binary files.")
      }
    case .tooLarge:
      unshowable("File too large to preview", detail: "Workroom can't show files over 8 MB.")
    case .failed(let reason):
      MessageState("Can't open file", systemImage: "exclamationmark.triangle", detail: reason)
    }
  }

  /// The file's path on this Mac, or nil for a file on a host.
  private var localURL: URL? {
    guard repositoryLocation == nil else { return nil }
    let path =
      descriptor.absolutePath ?? (directory as NSString).appendingPathComponent(descriptor.path)
    return URL(fileURLWithPath: path)
  }

  /// A file a file tab can't show (#906): binary, or over 8 MB. On this Mac, it can still be opened
  /// in the app macOS opens it with, or shown in Finder; on a host, no app on this Mac can open it.
  @ViewBuilder private func unshowable(_ title: String, detail: String) -> some View {
    if let url = localURL {
      // A file its app would run (an executable, an app, a script) is never opened from here: it
      // could be anything a repository holds. Reveal in Finder becomes the default then. Told off
      // the main actor; until it is, the button waits, off.
      MessageState(title, systemImage: "doc.fill", detail: detail) {
        if runsCode[url] != false {
          Button("Open with Default App") {}
            .disabled(true)
            .help(
              runsCode[url] == nil
                ? "Checking the file…" : "Workroom doesn't open files that run when opened"
            )
            .accessibilityIdentifier("file.unshowable.openDefault")
          Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            .buttonStyle(.borderedProminent)
            .help("Show the file in Finder")
            .accessibilityIdentifier("file.unshowable.revealInFinder")
        } else {
          // Never Workroom itself, when it is the default (ADR 0092): the file would come back.
          Button("Open with Default App") { TextFileDefaults.openOutsideWorkroom(url) }
            .buttonStyle(.borderedProminent)
            .help("Open the file in the app macOS opens it with")
            .accessibilityIdentifier("file.unshowable.openDefault")
          Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            .help("Show the file in Finder")
            .accessibilityIdentifier("file.unshowable.revealInFinder")
        }
      }
      .task(id: url) {
        guard runsCode[url] == nil else { return }
        // A file that can't be told in time is treated as one that runs.
        let runs =
          await GitRepositoryProbe.blockingRead("runs-code\u{0}\(url.path)", timeout: 3) {
            LocalFiles.runsCode(url)
          } ?? true
        runsCode[url] = runs
      }
    } else {
      MessageState(
        title, systemImage: "doc.fill",
        detail: "\(detail) It's on \(hostName ?? "its host"), so no app on this Mac can open it.")
    }
  }

  @ViewBuilder private func fileBody(_ document: FileDocument) -> some View {
    if showingPreview {
      // Rendered Markdown in a themed WKWebView — GFM tables, task lists, and mermaid diagrams,
      // all bundled/offline. Read-only, selectable, with externally-opening links. It renders the
      // buffer, so unsaved changes show (#896): `revision` says when it changed.
      let _ = document.revision
      MarkdownWebView(
        markdown: document.snapshot, tokens: tokens, generation: themeGeneration,
        onFirstRender: {
          // The UI-test seam pins the loading state on screen; the real loader is far too
          // short-lived for XCUITest to catch reliably (see UITestFixture.holdPreviewLoader).
          #if DEBUG
            if UITestFixture.holdPreviewLoader { return }
          #endif
          previewRendered = true
        }
      )
      // Hold the loader over the web view's boot window. The page paints no background of its
      // own, so the viewer's fill behind it is all that shows until the render lands, and the
      // cover draws none (a second fill would stack under glass, #729). Most previews paint in
      // under 100 ms, so the spinner only appears once the render has taken `DelayedSpinner.delay`.
      .overlay {
        if !previewRendered {
          centered { DelayedSpinner() }
            .transition(.opacity)
        }
      }
      .animation(.easeOut(duration: 0.12), value: previewRendered)
    } else {
      // Source: the text engine, editing the buffer, with line numbers, find's matches and
      // syntax colour for the lines near the view.
      FileTextView(
        document: document, isEditable: document.isEditable,
        typography: editor, zoom: zoom, softWrapOverride: softWrapOverride, tokens: tokens,
        themeGeneration: themeGeneration,
        label: (descriptor.path as NSString).lastPathComponent,
        find: find, findKey: ObjectIdentifier(document), isFocused: isFocused,
        reveal: reveal, onRevealPlaced: onRevealPlaced,
        takesKeyboard: takesKeyboard, onKeyboardTaken: onKeyboardTaken,
        indentation: indentation(document), commentStyle: commentStyle(document), tabID: tabID)
    }
  }

  private func centered<V: View>(@ViewBuilder _ inner: () -> V) -> some View {
    inner().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
  }
}

/// The preview loader's spinner, held back for `delay` so a fast render never flashes it. Each time
/// the cover appears it is a new view, so the wait starts again.
private struct DelayedSpinner: View {
  static let delay: Duration = .milliseconds(250)
  @State private var due = false

  var body: some View {
    ZStack {
      if due {
        ProgressView()
          .controlSize(.small)
          .accessibilityIdentifier("file.preview.loading")
          .transition(.opacity)
      }
    }
    .task {
      guard (try? await Task.sleep(for: Self.delay)) != nil else { return }
      withAnimation(.easeIn(duration: 0.12)) { due = true }
    }
  }
}
