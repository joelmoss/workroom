import AppKit
import WorkroomDomain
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

  /// ⌘= and ⇧⌘= zoom the focused file tab only when View ▸ Zoom In could: not under a sheet or any
  /// other modal, which the menu item is off for. A fresh registry, never `.shared`.
  func testTheZoomInAliasesWaitForAModal() {
    let store = store()
    store.openFilePreview(path: "Sources/main.swift")
    let window = NSWindow()
    let registry = WindowRegistry()
    registry.register(window: window, store: store)
    XCTAssertTrue(AppDelegate.zoomAliasStore(for: window, in: registry) === store)

    store.modals.pendingCommit = PendingCommit(sid: sid)
    XCTAssertNil(AppDelegate.zoomAliasStore(for: window, in: registry), "under a commit sheet")
    store.modals.pendingCommit = nil

    XCTAssertNil(AppDelegate.zoomAliasStore(for: NSWindow(), in: registry), "not our window")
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
