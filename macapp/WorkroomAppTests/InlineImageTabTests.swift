import AppKit
import Metal
import WorkroomDomain
import XCTest

@testable import Workroom

@MainActor
final class InlineImageTabTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "foo"), title: "foo", path: "/tmp", isMissing: false)

  private func store() -> AppStore {
    let projects = ProjectStore()
    projects.projects = [
      Project(
        path: "/p", vcs: "git",
        workrooms: [
          Workroom(name: "foo", path: "/tmp", vcsName: "workroom/foo", warnings: []),
          Workroom(name: "bar", path: "/tmp/bar", vcsName: "workroom/bar", warnings: []),
        ])
    ]
    let store = AppStore(projectStore: projects, notifications: NotificationCenterStore())
    isolate(store.terminals, service: isolatedPaneSessionService())
    store.services.notifier = SilentNotifier()
    return store
  }

  private func click(
    in panes: TerminalPanes, source: TerminalTab, for requestedTarget: TerminalTarget? = nil
  ) throws -> TerminalTab {
    guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Needs Metal") }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm_srgb, width: 2, height: 1, mipmapped: false)
    descriptor.storageMode = .shared
    let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    let pixels: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 128]
    texture.replace(
      region: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0, withBytes: pixels, bytesPerRow: 8)
    let send = try XCTUnwrap(panes.surface(source)?.onEvent)
    send(.cmdClickImage(texture))
    return try XCTUnwrap(
      panes.focusedTab(for: requestedTarget ?? target).flatMap { tab in
        guard case .inlineImage = tab.content else { return nil }
        return tab
      })
  }

  /// Suppress only the pop-out itself so the test never orders a real window front.
  private func detach(_ tab: TerminalTab, in panes: TerminalPanes, for target: TerminalTarget) {
    let receive = panes.onEvent
    panes.onEvent = nil
    panes.detachPane(tab.id, for: target, at: .zero)
    panes.onEvent = receive
    XCTAssertTrue(panes.detachedTabIDs.contains(tab.id))
  }

  func testCloseReturnsToSourceEvenAfterVisitingAnotherTab() throws {
    let panes = makeIsolatedPanes()
    let source = panes.addTab(for: target)
    let image = try click(in: panes, source: source)
    XCTAssertNil(TabSession(key: "snapshot", tab: image))
    XCTAssertFalse(image.isPreview)
    XCTAssertNil(image.filePath)
    let other = panes.addTab(for: target)
    panes.focus(image.id, for: target)
    panes.closeTab(image.id, for: target)
    XCTAssertEqual(panes.focusedTab(for: target)?.id, source.id)
    XCTAssertNotNil(panes.surface(other))
  }

  func testClosingSnapshotInSplitReturnsToSourceOutsideSplit() throws {
    let panes = makeIsolatedPanes()
    let source = panes.addTab(for: target)
    let image = try click(in: panes, source: source)
    let other = panes.addTab(for: target)
    panes.moveTabIntoSplit(image.id, ontoEdge: .right, of: other.id, for: target)
    XCTAssertNotNil(panes.split(for: target))
    panes.closeTab(image.id, for: target)
    XCTAssertEqual(panes.focusedTab(for: target)?.id, source.id)
  }

  func testDetachedSourceOpensImageInItsWorkroomAndRaisesTheWindow() throws {
    let owner = store()
    let window = NSWindow()
    owner.hostWindow = window
    var raised: [NSWindow] = []
    owner.raiseWindow = { raised.append($0) }
    let source = owner.terminals.addTab(for: target)
    detach(source, in: owner.terminals, for: target)
    owner.selectedTargetID = .workroom(project: "/p", name: "bar")
    let image = try click(in: owner.terminals, source: source)
    XCTAssertEqual(owner.selectedTarget?.id, target.id)
    XCTAssertEqual(owner.terminals.focusedTab(for: target)?.id, image.id)
    XCTAssertEqual(raised, [window])
  }

  func testDetachedQuickTerminalSourceBringsBackHiddenPanelOnImage() throws {
    let host = makeQuickTerminalHost(notifications: NotificationCenterStore())
    let source = host.terminals.addTab(for: host.target)
    detach(source, in: host.terminals, for: host.target)
    var revealed: [UUID?] = []
    host.onReveal = { revealed.append($0) }
    let image = try click(in: host.terminals, source: source, for: host.target)
    XCTAssertEqual(revealed, [image.id])
  }

  func testClosingKeyDetachedImageReturnsToSourceAfterSelectingAnotherTab() throws {
    let owner = store()
    let window = NSWindow()
    owner.hostWindow = window
    var raised: [NSWindow] = []
    owner.raiseWindow = { raised.append($0) }
    let panes = owner.terminals
    let source = panes.addTab(for: target)
    let image = try click(in: panes, source: source)
    detach(image, in: panes, for: target)
    let other = panes.addTab(for: target)
    XCTAssertEqual(panes.focusedTab(for: target)?.id, other.id)

    let focus = DetachedFocus()
    panes.focusHost = focus
    focus.keyTab = image.id
    let receive = panes.onEvent
    panes.onEvent = { event in
      if case .paneDocked = event { focus.keyTab = nil }
      receive?(event)
    }
    owner.requestCloseTerminalTab(image.id, for: target)
    XCTAssertNil(focus.keyTab)
    XCTAssertEqual(panes.focusedTab(for: target)?.id, source.id)
    XCTAssertEqual(raised, [window])
  }

  func testClosingBackgroundDetachedImageDoesNotRaiseSourceDespiteSelectedSlot() throws {
    let host = makeQuickTerminalHost(notifications: NotificationCenterStore())
    let other = host.terminals.addTab(for: host.target)
    detach(other, in: host.terminals, for: host.target)
    let source = host.terminals.addTab(for: host.target)
    detach(source, in: host.terminals, for: host.target)
    let image = try click(in: host.terminals, source: source, for: host.target)
    detach(image, in: host.terminals, for: host.target)
    let focus = DetachedFocus()
    focus.keyTab = other.id
    host.terminals.focusHost = focus
    defer { withExtendedLifetime(focus) {} }
    var revealed: [UUID?] = []
    host.onReveal = { revealed.append($0) }
    host.requestCloseTerminalTab(image.id, for: host.target)
    XCTAssertNil(host.terminals.tab(image.id, for: host.target))
    XCTAssertTrue(revealed.isEmpty)
  }

  func testClosingFocusedImageFindsSourceMovedToAnotherWindow() throws {
    let host = makeQuickTerminalHost(notifications: NotificationCenterStore())
    let panel = KeyWindow()
    host.hostWindow = panel
    defer { withExtendedLifetime(panel) {} }
    let source = host.terminals.addTab(for: host.target)
    let image = try click(in: host.terminals, source: source, for: host.target)
    let owner = store()
    let window = NSWindow()
    owner.hostWindow = window
    var raised: [NSWindow] = []
    owner.raiseWindow = { raised.append($0) }
    WindowRegistry.shared.register(window: window, store: owner)
    defer { WindowRegistry.shared.unregister(window: window) }
    let moved = try XCTUnwrap(host.terminals.handOffTab(source.id, from: host.target, to: target))
    owner.terminals.adopt(moved, reopen: { _, _ in false })
    owner.terminals.addTab(for: target)
    owner.selectedTargetID = .workroom(project: "/p", name: "bar")
    host.requestCloseTerminalTab(image.id, for: host.target)
    XCTAssertEqual(owner.selectedTarget?.id, target.id)
    XCTAssertEqual(owner.terminals.focusedTab(for: target)?.id, source.id)
    XCTAssertEqual(raised, [window])
  }

  func testClosingImageInBackgroundWorkroomDoesNotFollowMovedSource() throws {
    let owner = store()
    let window = KeyWindow()
    owner.hostWindow = window
    defer { withExtendedLifetime(window) {} }
    owner.raiseWindow = { _ in XCTFail("A background close raised a window") }
    let panes = owner.terminals
    let source = panes.addTab(for: target)
    let image = try click(in: panes, source: source)
    owner.selectedTargetID = .workroom(project: "/p", name: "bar")
    let into = try XCTUnwrap(owner.selectedTarget)
    let moved = try XCTUnwrap(panes.handOffTab(source.id, from: target, to: into))
    panes.adopt(moved, reopen: { _, _ in false })
    let other = panes.addTab(for: into)
    owner.requestCloseTerminalTab(image.id, for: target)
    XCTAssertEqual(panes.focusedTab(for: into)?.id, other.id)
  }

  func testSnapshotSurvivesClosingSourceAndDoesNotRestoreMissingTab() async throws {
    let panes = makeIsolatedPanes()
    let other = panes.addTab(for: target)
    let source = panes.addTab(for: target)
    let tab = try click(in: panes, source: source)
    panes.closeTab(source.id, for: target)
    guard case .inlineImage(let snapshot) = panes.focusedTab(for: target)?.content else {
      return XCTFail("Closing the terminal lost its snapshot")
    }
    await snapshot.load()
    let image = try XCTUnwrap(snapshot.image)
    XCTAssertEqual(image.width, 2)
    let bytes = try XCTUnwrap(image.dataProvider?.data)
    XCTAssertEqual(bytes as Data, Data([255, 0, 0, 255, 0, 255, 0, 128]))
    panes.closeTab(tab.id, for: target)
    XCTAssertEqual(panes.focusedTab(for: target)?.id, other.id)
  }
}

private final class KeyWindow: NSWindow {
  override var isKeyWindow: Bool { true }
}

@MainActor
private final class DetachedFocus: PaneFocusHost {
  var keyTab: UUID?
  var isHostWindowKey: Bool { false }
  var primaryTargetID: TerminalTarget.ID? { nil }
  func detachedWindowIsKey(forTab tabID: UUID) -> Bool? { keyTab == tabID }
}
