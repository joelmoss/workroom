import Defaults
import DesignSystem
import SwiftUI
import SyntaxHighlighting
import WorkroomVCS

/// Read-only viewer for a working-tree file, shown in a content tab when a file is picked in the
/// inspector's Files section. Reads the file off-main and shows all of it, up to 8 MB, in the text
/// engine with line numbers (`FileTextView`), coloured by the same tree-sitter grammars the diff
/// viewer uses (#895). It is read-only: editing stays in the terminal or the external editor
/// (⌘-click a file in the Files panel). Binary / too-large / unreadable files show a placeholder
/// instead.
struct PlainFileViewer: View {
  let descriptor: FileDescriptor
  /// The workroom directory the repo-relative `descriptor.path` resolves against.
  let directory: String
  /// Where the file is read when it isn't a path on this Mac: a remote workroom's location on its
  /// host (#253). nil resolves `directory` locally.
  var repositoryLocation: RepositoryLocation? = nil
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
  /// The shared in-file find state (owned by `AppStore`). The focused viewer feeds it its text.
  @ObservedObject var find: FileFindModel

  // Settings ▸ Editor, and the terminal's font it follows until one is chosen: read in `body`, so
  // a change there redraws the text at once.
  @Default(.editorFontFamily) private var editorFamily
  @Default(.editorFontSize) private var editorSize
  @Default(.editorSoftWrap) private var editorSoftWrap
  @Default(.terminalFontFamily) private var terminalFamily
  @Default(.terminalFontWeight) private var terminalWeight
  @Default(.terminalFontSize) private var terminalSize

  /// The read, its stale-load guard and its classification. `@State`, so it lives as long as this
  /// view's identity: a retarget to another file reuses it, a reopened tab starts a fresh one.
  @State private var loader = FileContentLoader()
  /// Whether the Markdown preview has painted its first render. Until `__render` has run and WebKit
  /// has painted, the `WKWebView` is an empty rectangle, so the preview covers it with a themed panel.
  @State private var previewRendered = false
  @Environment(\.themeTokens) private var tokens
  /// The theme's apply count, which keys the highlight and the Markdown render: a re-apply of the
  /// same theme still recolours them.
  private var themeGeneration: Int { ThemeService.shared.generation }

  /// Whether this file is Markdown (preview mode is offered only then).
  private var isMarkdown: Bool { PlainFileViewer.isMarkdown(descriptor.path) }
  /// Rendered preview vs. source. Markdown defaults to preview; the tab toolbar's switch overrides it
  /// via `previewOverride`. Non-Markdown files are always source.
  private var showingPreview: Bool { isMarkdown && (previewOverride ?? true) }

  /// Whether the file at `path` is Markdown — the one file kind that offers a rendered preview. Shared
  /// with the tab strip so its Source/Preview switch appears for exactly these tabs.
  nonisolated static func isMarkdown(_ path: String) -> Bool {
    SyntaxLanguage.grammar(forPath: path) == .markdown
  }

  /// The script approval sheet's code font (`ScriptCodeView`). A file tab draws in Settings ▸
  /// Editor's.
  static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

  /// Settings ▸ Editor's font at this tab's zoom.
  private var editorFont: NSFont {
    var terminal = TerminalTypography.current
    terminal.family = terminalFamily
    terminal.weight = terminalWeight
    terminal.size = terminalSize
    return EditorTypography(family: editorFamily, size: editorSize, softWrap: editorSoftWrap)
      .font(zoom: zoom, terminal: terminal)
  }

  var body: some View {
    content(for: shown)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      // Find bar (source mode only — preview has no in-text find), top-trailing over a focused pane.
      .overlay(alignment: .topTrailing) {
        if isFocused && !showingPreview { FileFindBar(model: find) }
      }
      .background(ThemeFill.background)
      .task(id: directory + "\u{1F}" + descriptor.path) {
        previewRendered = false  // a new file means a new render to wait for
        let loaded = await loader.load(
          path: descriptor.path, directory: directory, location: repositoryLocation)
        // Search it once it's on screen.
        if let loaded, isFocused { find.setSource(text: loaded, key: findKey) }
      }
      // Feed the find model this file's text when focus arrives, so a search runs against what's
      // actually on screen.
      .onChange(of: isFocused) { _, focused in
        if focused { find.setSource(text: text, key: findKey) }
      }
      // Toggling Source/Preview swaps which branch of `fileBody` exists, so returning to Preview
      // builds a new preview, which has a render to wait for — the loader has to come back with it.
      .onChange(of: showingPreview) { _, preview in if preview { previewRendered = false } }
  }

  /// The file this viewer names.
  private var fileKey: FileTextCache.Key {
    FileTextCache.Key(directory: directory, path: descriptor.path, location: repositoryLocation)
  }

  /// What shows for it: in the frame that first names it, the text it had when last read.
  private var shown: LoadState<FileContentLoader.Text> { loader.shown(for: fileKey) }

  /// Whose text find searches: this viewer's, as it last loaded. Unique across panes (the
  /// loader's identity) and across reads that changed the text.
  private var findKey: AnyHashable {
    let read = if case .loaded(let text) = shown { text.id } else { 0 }
    return AnyHashable([ObjectIdentifier(loader).hashValue, read])
  }

  /// The file's text, empty until a text file loads.
  private var text: String {
    if case .loaded(let text) = shown { return text.content }
    return ""
  }

  // MARK: Body

  @ViewBuilder private func content(for state: LoadState<FileContentLoader.Text>) -> some View {
    switch state {
    case .loading:
      centered { ProgressView().controlSize(.small) }
    case .loaded(let text):
      fileBody(text)
    case .empty:
      MessageState("Empty file", systemImage: "doc")
    case .binary:
      MessageState("Binary file", systemImage: "doc.fill", detail: "No preview available.")
    case .tooLarge:
      MessageState(
        "File too large to preview", systemImage: "doc.fill",
        detail: "Open it in your editor (⌘-click in the Files list).")
    case .failed(let reason):
      MessageState("Can't open file", systemImage: "exclamationmark.triangle", detail: reason)
    }
  }

  @ViewBuilder private func fileBody(_ text: FileContentLoader.Text) -> some View {
    if showingPreview {
      // Rendered Markdown in a themed WKWebView — GFM tables, task lists, and mermaid diagrams,
      // all bundled/offline. Read-only, selectable, with externally-opening links.
      MarkdownWebView(
        markdown: text.content, tokens: tokens, generation: themeGeneration,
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
      // Source: the text engine, read-only and selectable, with line numbers, find's matches and
      // syntax colour for the lines near the view.
      FileTextView(
        content: text.content, contentID: text.id, grammar: text.grammar,
        parsed: text.document, onParse: { [text] in text.document = $0 },
        font: editorFont, wraps: softWrapOverride ?? editorSoftWrap, tokens: tokens,
        themeGeneration: themeGeneration,
        label: (descriptor.path as NSString).lastPathComponent,
        find: find, findKey: findKey, isFocused: isFocused)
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
