import AppKit
import Defaults
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// View ▸ Zoom In, Zoom Out, Actual Size and Soft Wrap act on the focused file tab (#895), and on
/// nothing else: with a terminal focused they are off, so ⌘+, ⌘- and ⌘0 stay the terminal's.
@MainActor
final class AppStoreFileTabTests: XCTestCase {
  private let sid = SidebarID.workroom(project: "/a", name: "main")

  private func store() -> AppStore {
    let store = makeStore([
      Project(
        path: "/a", vcs: "git",
        workrooms: [Workroom(name: "main", path: "/a/main", vcsName: "main", warnings: [])])
    ])
    store.selectedTargetID = sid
    store.newTerminalInSelectedTarget()
    return store
  }

  private func focused(_ store: AppStore) -> TerminalTab? {
    store.terminals.focusedTab(for: store.target(for: sid)!)
  }

  /// Go ▸ Scroll to Top and Scroll to Bottom are the focused terminal's: with a file tab focused
  /// they are off, so ⌘↑ and ⌘↓ reach the file and move to its start and end, as in NSTextView.
  /// They were on whenever the workroom had a tab, and took the keys to scroll no terminal.
  func testScrollToTopAndBottomAreTheFocusedTerminals() {
    let store = store()
    XCTAssertTrue(store.canScrollFocusedTerminal)
    store.openFilePreview(path: "Sources/main.swift")
    XCTAssertFalse(store.canScrollFocusedTerminal)
  }

  func testImageFilesRejectGoToLineEvenBeforeTheCanvasAppears() throws {
    let store = store()
    let target = try XCTUnwrap(store.target(for: sid))
    let window = NSWindow()
    let registry = WindowRegistry()
    registry.register(window: window, store: store)
    store.openFilePreview(path: "\(UUID()).png")
    let tab = try XCTUnwrap(focused(store))
    guard case .file(let file) = tab.content else { return XCTFail("Expected a file") }
    let key = FileDocuments.Key(file: file, in: target)
    let document = FileDocuments.shared.document(for: key)
    defer { FileDocuments.shared.discard(key) }
    document.apply(
      FileContents(data: FileDocumentImageTests.png(width: 8, height: 8), access: .writable))
    XCTAssertNil(GoToFile.lineTarget(for: window, in: registry))
    XCTAssertNil(store.focusedFileTab)
    document.apply(FileContents(data: Data("text".utf8), access: .writable))
    XCTAssertNotNil(GoToFile.lineTarget(for: window, in: registry))
    XCTAssertEqual(store.focusedFileTab?.id, tab.id)
  }

  func testATerminalHasNoFileTabToZoomOrWrap() {
    let store = store()
    XCTAssertNil(store.focusedFileTab)
    store.zoomFocusedFileTab(.zoomIn)
    store.toggleSoftWrapInFocusedFileTab()
    XCTAssertEqual(focused(store)?.fileZoom, 0)
    XCTAssertNil(focused(store)?.softWrapOverride)
  }

  func testZoomStepsTheFocusedFileTabAndActualSizeResetsIt() {
    let store = store()
    store.openFilePreview(path: "Sources/main.swift")
    XCTAssertNotNil(store.focusedFileTab)
    store.zoomFocusedFileTab(.zoomIn)
    store.zoomFocusedFileTab(.zoomIn)
    XCTAssertEqual(focused(store)?.fileZoom, 2)
    store.zoomFocusedFileTab(.zoomOut)
    XCTAssertEqual(focused(store)?.fileZoom, 1)
    store.zoomFocusedFileTab(.actualSize)
    XCTAssertEqual(focused(store)?.fileZoom, 0)
    XCTAssertFalse(store.canZoomFocusedFileTab(.actualSize), "already its own size")
    XCTAssertTrue(store.canZoomFocusedFileTab(.zoomIn))
  }

  /// Soft Wrap flips what the tab shows now: the default until the tab has its own.
  func testSoftWrapFlipsTheFocusedFileTabFromTheDefault() {
    let store = store()
    store.openFilePreview(path: "Sources/main.swift")
    let wrapsByDefault = EditorTypography.current.softWrap
    XCTAssertEqual(store.focusedFileTabWraps, wrapsByDefault)
    store.toggleSoftWrapInFocusedFileTab()
    XCTAssertEqual(focused(store)?.softWrapOverride, !wrapsByDefault)
    XCTAssertEqual(store.focusedFileTabWraps, !wrapsByDefault)
    store.toggleSoftWrapInFocusedFileTab()
    XCTAssertEqual(store.focusedFileTabWraps, wrapsByDefault)
  }

  /// A Markdown file showing its rendered preview has no text to zoom or wrap.
  func testAMarkdownPreviewIsNoFileTabToZoom() {
    let store = store()
    store.openFilePreview(path: "README.md")
    XCTAssertNil(store.focusedFileTab, "a Markdown file opens rendered")
    let tab = focused(store)!
    store.terminals.setMarkdownPreview(false, forTab: tab.id, in: store.target(for: sid)!)
    XCTAssertNotNil(store.focusedFileTab, "its source is a file tab's text")
  }

  /// Settings ▸ Editor's "Open Markdown files as Source" opens a Markdown file at its text.
  func testMarkdownOpensAsSourceWhenTheSettingSaysSo() {
    let saved = Defaults[.markdownOpensPreview]
    defer { Defaults[.markdownOpensPreview] = saved }
    Defaults[.markdownOpensPreview] = false
    let store = store()
    store.openFilePreview(path: "README.md")
    XCTAssertNotNil(store.focusedFileTab, "the Markdown file opens at its source")
  }

  /// ⌘= and ⇧⌘= zoom the focused file tab only when View ▸ Zoom In could: not under a sheet or any
  /// other modal, which the menu item is off for. A fresh registry, never `.shared`.
  func testTheZoomInAliasesWaitForAModal() {
    let store = store()
    store.openFilePreview(path: "Sources/main.swift")
    let window = NSWindow()
    let registry = WindowRegistry()
    registry.register(window: window, store: store)
    XCTAssertEqual(
      AppDelegate.zoomAliasTarget(for: window, in: registry)?.tab.id, store.focusedFileTab?.id)

    store.modals.pendingCommit = PendingCommit(sid: sid)
    XCTAssertNil(AppDelegate.zoomAliasTarget(for: window, in: registry), "under a commit sheet")
    store.modals.pendingCommit = nil

    XCTAssertNil(AppDelegate.zoomAliasTarget(for: NSWindow(), in: registry), "not our window")
  }

  /// A file tab moved into its own window is what View ▸ Zoom, Soft Wrap and ⌘= act on while that
  /// window is key, not the main window's focused tab; a terminal moved out keeps its keys.
  func testAFileTabInItsOwnWindowIsWhatTheCommandsActOn() throws {
    let store = store()
    let target = try XCTUnwrap(store.target(for: sid))
    let terminal = try XCTUnwrap(focused(store))
    store.openFilePreview(path: "Sources/main.swift")
    let file = try XCTUnwrap(store.focusedFileTab)
    store.terminals.detachPane(file.id, for: target, at: .zero)
    store.terminals.focus(terminal.id, for: target)
    XCTAssertNil(store.focusedFileTab, "the main window shows the terminal")
    let registry = WindowRegistry()
    registry.register(window: NSWindow(), store: store)

    let commands = try XCTUnwrap(
      AppStore.fileTabCommands(store: store, detachedTabID: file.id, in: registry))
    XCTAssertEqual(commands.tab.id, file.id)
    commands.zoom(.zoomIn)
    XCTAssertEqual(store.terminals.tab(file.id, for: target)?.fileZoom, 1)

    let window = DetachedPaneWindow()
    window.tabID = file.id
    AppDelegate.zoomAliasTarget(for: window, in: registry)?.zoom(.zoomIn)
    XCTAssertEqual(store.terminals.tab(file.id, for: target)?.fileZoom, 2, "⌘= in its window")
    store.modals.pendingCommit = PendingCommit(sid: sid)
    XCTAssertNil(AppDelegate.zoomAliasTarget(for: window, in: registry), "under a commit sheet")
    store.modals.pendingCommit = nil

    window.tabID = terminal.id
    XCTAssertNil(
      AppStore.fileTabCommands(store: store, detachedTabID: terminal.id, in: registry),
      "a terminal in its own window")
    XCTAssertNil(AppDelegate.zoomAliasTarget(for: window, in: registry))
  }

  /// Zoom In shows ⌘+, as in every Mac app, and answers ⌘+ typed as ⇧⌘= on a US layout (read
  /// here from a real key event, as the key monitor reads it) and ⌘= too.
  func testZoomInIsCommandPlusAndAnswersCommandEquals() throws {
    let table = ShortcutTable.defaults
    XCTAssertEqual(table.chord(for: .zoomIn)?.label, "⌘+")
    let shiftEquals = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
        windowNumber: 0, context: nil, characters: "+", charactersIgnoringModifiers: "=",
        isARepeat: false, keyCode: 24))
    XCTAssertTrue(AppDelegate.isZoomInAlias(KeyChord(shiftEquals), in: table))
    XCTAssertTrue(AppDelegate.isZoomInAlias(.key("=", .command), in: table))
    XCTAssertFalse(AppDelegate.isZoomInAlias(.key("-", .command), in: table))

    // Zoom In moved off ⌘+: ⌘= is no longer its.
    let moved = ShortcutTable(overrides: [ShortcutAction.zoomIn.rawValue: .unset])
    XCTAssertFalse(AppDelegate.isZoomInAlias(.key("=", .command), in: moved))
  }
}
