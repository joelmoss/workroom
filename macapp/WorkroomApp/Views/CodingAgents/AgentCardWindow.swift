import AppKit
import DesignSystem
import SwiftUI
import WorkroomDomain

// The agent card's window (#922, #925): a borderless child panel of the Agents view's window, so
// the card can reach past the window's edge while kept on the screen (`AgentCardPlacement`). It
// never takes the keyboard: the list, or the terminal, keeps it. Hidden from VoiceOver, since the
// row's own label reads everything the card shows; a UI-test launch keeps it visible to XCUITest.

/// The card's panel: never key or main, so the keyboard stays where it is. Not there for VoiceOver
/// at all, the window nor what it holds (#922 story 55): the row's label reads everything the
/// card shows. A UI-test launch keeps both, so XCUITest finds the card.
final class AgentCardPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  /// Only a UI-test launch exposes the card to accessibility. `isFixture` exists only in Debug.
  static var isExposed: Bool {
    #if DEBUG
      AppEnvironment.current.isFixture
    #else
      false
    #endif
  }

  private var isExposed: Bool { Self.isExposed }

  override func isAccessibilityElement() -> Bool {
    isExposed && super.isAccessibilityElement()
  }

  override func accessibilityChildren() -> [Any]? {
    isExposed ? super.accessibilityChildren() : []
  }
}

/// Where the card's window is and what it holds, for the views it hosts.
@MainActor
@Observable
final class AgentCardWindowModel {
  /// The tallest the card may be: the screen's visible height, less its margins.
  var maxHeight: CGFloat = 800
  /// The open card's session's last screen read, kept past its host's link going down, when its
  /// preview no longer has it (#922 story 52).
  var lastCapture: (session: UUID, text: String)?
}

/// Owns one Agents view's card window: shows it beside the row the presenter opened, sizes it to
/// its card, and takes it away. The Agents view hands it the presenter's state as it changes.
@MainActor
final class AgentCardWindow: NSObject {
  /// Every Agents view's card window, for the app's key monitor: ⌥ and Esc reach the presenters
  /// through here.
  private(set) static var live = WeakList<AgentCardWindow>()

  let presenter: AgentCardPresenter
  let list: AgentsList
  let model = AgentCardWindowModel()
  /// The Agents view's list has keyboard focus: Esc is its own then, else it goes on.
  var listHasFocus = false
  /// The pointer came onto (true) or left the card: the list's rows hold their order meanwhile.
  var onPointerInCard: (Bool) -> Void = { _ in }

  private var panel: AgentCardPanel?
  /// The rows' anchors by id, and the list's, which give their places on screen.
  private var rowAnchors: [UUID: AgentCardAnchorView] = [:]
  private weak var listAnchor: AgentCardAnchorView?
  /// The row the window is placed for, and where: the row's top on screen, the sidebar's edges and
  /// the screen's visible frame, read when its card opened, so a row that moves section (after an
  /// answer) moves no card under the pointer. A keyboard scroll settling reads it again
  /// (`AgentCardPlacement.standing`).
  private var placedRow: UUID?
  private var placement: AgentCardPlacement.Anchor?
  /// The card's size as last laid out.
  private var size: CGSize?
  private var isShown = false

  /// The empty edge around the card its drawn shadow falls in, as the switcher rail's.
  static let shadowMargin = SwitcherRailLayout.shadowMargin

  private var observers: [NSObjectProtocol] = []

  init(presenter: AgentCardPresenter, list: AgentsList) {
    self.presenter = presenter
    self.list = list
    super.init()
    Self.live.insert(self)
    let center = NotificationCenter.default
    // Leaving the app (⌘Tab with the pointer in the card) may never say the pointer left: the
    // card closes rather than come back over the user's work.
    observers.append(
      center.addObserver(
        forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.presenter.stop() }
      })
    // The user scrolling the list, with a wheel or a trackpad: the card would point at a row that
    // has moved. Programmatic scrolls (↑ and ↓ bringing a row into view) aren't live scrolls.
    observers.append(
      center.addObserver(
        forName: NSScrollView.willStartLiveScrollNotification, object: nil, queue: .main
      ) { [weak self] note in
        guard let scrollView = note.object as? NSScrollView else { return }
        MainActor.assumeIsolated { self?.liveScrollStarted(in: scrollView) }
      })
  }

  private func liveScrollStarted(in scrollView: NSScrollView) {
    guard presenter.openRow != nil, let anchor = listAnchor, let window = anchor.window,
      scrollView.window === window
    else { return }
    let list = anchor.convert(anchor.bounds, to: nil)
    let scrolled = scrollView.convert(scrollView.bounds, to: nil)
    guard scrolled.contains(NSPoint(x: list.midX, y: list.midY)) else { return }
    presenter.scrolled()
  }

  // MARK: Anchors

  func register(_ anchor: AgentCardAnchorView, row: UUID?) {
    if let row {
      rowAnchors = rowAnchors.filter { $0.value !== anchor }
      rowAnchors[row] = anchor
      // The open card waits for this row to come on screen: place it once SwiftUI has laid the
      // row out, after this update.
      if row == presenter.openRow, placedRow != row {
        DispatchQueue.main.async { [weak self] in self?.update() }
      }
    } else {
      listAnchor = anchor
    }
  }

  func unregister(_ anchor: AgentCardAnchorView) {
    rowAnchors = rowAnchors.filter { $0.value !== anchor }
  }

  // MARK: Showing

  /// The presenter's open row or its peek changed: show, move or take away the window.
  func update() { stand(settled: false) }

  /// ↑ or ↓ scrolled the chosen row into view, and SwiftUI says the scroll has ended: the open
  /// card takes its row's place. Read again once the scroll must have ended, since SwiftUI may
  /// say so before the list (AppKit's) has moved. A row not on screen yet keeps the card waiting:
  /// only `rowWait` running out closes it.
  func scrollSettled() {
    remeasure()
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrollTime) { [weak self] in
      self?.remeasure()
    }
  }

  /// Longer than ↑ and ↓'s scroll (0.15 s).
  static let scrollTime: TimeInterval = 0.25
  /// How long a card may wait, hidden, for its row to come on screen before it closes: longer
  /// than ↑ and ↓'s scroll.
  static let rowWait: TimeInterval = 0.4

  /// The open card takes its row's place now, if its row is on screen to measure.
  private func remeasure() {
    guard let id = presenter.openRow, measure(id) != nil else { return }
    stand(settled: true)
  }

  private func stand(settled: Bool) {
    guard let id = presenter.openRow else { return hide() }
    let standing = AgentCardPlacement.standing(
      open: id, placedRow: placedRow, current: placement, measured: measure(id),
      settled: settled)
    switch standing {
    case .placed(let anchor):
      placement = anchor
      placedRow = id
      model.maxHeight = max(200, anchor.visible.height - AgentCardPlacement.screenMargin * 2)
      show()
    case .waiting:
      // Never beside another row: hidden until this one is on screen (its anchor registers, or
      // the scroll settles), or closed once it has had time to come.
      hide()
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.rowWait) { [weak self] in
        guard let self, self.presenter.openRow == id, self.placedRow != id else { return }
        self.stand(settled: true)
      }
    case .gone:
      hide()
      presenter.scrolled()
    }
  }

  /// The card laid itself out at `size`: the window takes its size, its top where it was.
  func place(_ size: CGSize) {
    self.size = size
    guard isShown, let panel, let placement else { return }
    let frame = AgentCardPlacement.frame(
      size: size, rowTop: placement.rowTop, sidebar: placement.sidebar,
      visible: placement.visible)
    let margin = Self.shadowMargin
    panel.setFrame(frame.insetBy(dx: -margin, dy: -margin), display: true)
    trackPointer(in: panel)
    if panel.alphaValue < 1, !fadingIn { fade(panel, to: 1, duration: 0.12) }
  }

  // The panel never becomes key. Track the card itself, excluding the transparent shadow, even
  // when SwiftUI misses the hover as the pointer crosses from the row into this window.
  private var cardArea: NSTrackingArea?
  private var pointerInside = false

  private func trackPointer(in panel: AgentCardPanel) {
    guard let content = panel.contentView else { return }
    let margin = Self.shadowMargin
    let rect = content.bounds.insetBy(dx: margin, dy: margin)
    if cardArea?.rect != rect {
      if let cardArea { content.removeTrackingArea(cardArea) }
      let area = NSTrackingArea(
        rect: rect, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
      content.addTrackingArea(area)
      cardArea = area
    }
    // Moving or resizing the panel under a stationary pointer needn't send an enter or exit.
    let point = content.convert(panel.mouseLocationOutsideOfEventStream, from: nil)
    setPointerInside(rect.contains(point))
  }

  @objc(mouseEntered:) private func mouseEntered(with event: NSEvent) {
    if event.trackingArea === cardArea { setPointerInside(true) }
  }

  @objc(mouseExited:) private func mouseExited(with event: NSEvent) {
    if event.trackingArea === cardArea { setPointerInside(false) }
  }

  private func setPointerInside(_ inside: Bool) {
    guard pointerInside != inside else { return }
    pointerInside = inside
    if inside {
      presenter.pointerEnteredCard()
    } else {
      presenter.pointerLeftCard()
    }
    onPointerInCard(inside)
  }

  /// The Agents view went: the window goes with it.
  func tearDown() {
    hide()
    Self.live.remove(self)
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    panel?.close()
    panel = nil
  }

  private func show() {
    let panel = ensurePanel()
    guard let parent = listAnchor?.window else { return }
    if panel.parent !== parent {
      panel.parent?.removeChildWindow(panel)
      panel.alphaValue = 0
      parent.addChildWindow(panel, ordered: .above)
    }
    if !isShown {
      isShown = true
      panel.alphaValue = 0
      panel.orderFront(nil)
    }
    if let size { place(size) }
  }

  private func hide() {
    placedRow = nil
    placement = nil
    guard isShown, let panel else { return }
    isShown = false
    fadingIn = false
    if let cardArea { panel.contentView?.removeTrackingArea(cardArea) }
    cardArea = nil
    setPointerInside(false)
    panel.parent?.removeChildWindow(panel)
    panel.orderOut(nil)
    panel.alphaValue = 0
  }

  /// Row `id`'s place on screen, beside the sidebar: nil when it isn't on screen.
  private func measure(_ id: UUID) -> AgentCardPlacement.Anchor? {
    guard let row = rowAnchors[id], let rowRect = row.screenRect,
      let listRect = listAnchor?.screenRect,
      let screen = listAnchor?.window?.screen ?? NSScreen.main
    else { return nil }
    return AgentCardPlacement.Anchor(
      rowTop: rowRect.maxY,
      sidebar: AgentCardPlacement.Sidebar(minX: listRect.minX, maxX: listRect.maxX),
      visible: screen.visibleFrame)
  }

  private var fadingIn = false

  private func fade(_ panel: NSPanel, to alpha: CGFloat, duration: TimeInterval) {
    let instant = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    fadingIn = true
    NSAnimationContext.runAnimationGroup { context in
      context.duration = instant ? 0 : duration
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = alpha
    } completionHandler: {
      MainActor.assumeIsolated { self.fadingIn = false }
    }
  }

  private func ensurePanel() -> AgentCardPanel {
    if let panel { return panel }
    let panel = AgentCardPanel(
      contentRect: NSRect(x: 0, y: 0, width: AgentCardPlacement.cardWidth, height: 200),
      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = true
    // Clear and non-opaque, so the terminals behind it keep drawing (`SwitcherPanel`'s reason);
    // it draws its own shadow, since a borderless panel casts none.
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.isReleasedWhenClosed = false
    panel.isExcludedFromWindowsMenu = true
    panel.animationBehavior = .none
    panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    panel.title = "Agent card"
    panel.setAccessibilityIdentifier("agents.card.window")
    let content = HaloContentView()
    let host = NSHostingView(
      rootView: AgentCardRoot(window: self, presenter: presenter, list: list, model: model)
        .themeTokensRoot())
    host.autoresizingMask = [.width, .height]
    host.frame = content.bounds
    content.addSubview(host)
    panel.contentView = content
    self.panel = panel
    return panel
  }

  // MARK: Actions

  /// The card's body or screen was clicked: its terminal, as a click on the row goes there.
  fileprivate func goToTerminal(_ row: AgentRow) {
    presenter.clicked()
    AgentsSidebarRow.activate(row)
  }

  fileprivate func answer(_ answer: AgentAnswer, row: UUID) {
    guard let session = AgentsDirectory.shared.session(row) else { return NSSound.beep() }
    AgentAnswerers.shared.answer(answer, for: session)
  }

  fileprivate func openPullRequest(_ pullRequest: AgentChanges.PullRequest) {
    guard let url = URL(string: pullRequest.url) else { return NSSound.beep() }
    NSWorkspace.shared.open(url)
  }

  // MARK: Keys, from the app's key monitor

  /// ⌥ went down or up, in any window: each Agents view's presenter decides if it is its.
  static func optionChanged(held: Bool) {
    for window in live.elements { window.presenter.optionChanged(held: held) }
  }

  /// Esc in `window`: closes that window's open card. Returns whether the key is taken: only
  /// while the Agents view's list has the keyboard, so a terminal always gets its Esc.
  static func escape(in window: NSWindow?) -> Bool {
    var taken = false
    for card in live.elements where card.listAnchor?.window === window {
      if card.presenter.escape(), card.listHasFocus { taken = true }
    }
    return taken
  }
}

// MARK: Anchors

/// An empty view behind a row, or the list, that says where it is on screen.
final class AgentCardAnchorView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Its frame on screen, while it is in a window.
  var screenRect: NSRect? {
    guard let window else { return nil }
    return window.convertToScreen(convert(bounds, to: nil))
  }
}

/// Puts an `AgentCardAnchorView` behind a row (`row`) or the list (nil), registered with `window`.
struct AgentCardAnchor: NSViewRepresentable {
  let window: AgentCardWindow?
  var row: UUID?

  func makeNSView(context: Context) -> AgentCardAnchorView { AgentCardAnchorView() }

  func updateNSView(_ view: AgentCardAnchorView, context: Context) {
    window?.register(view, row: row)
  }

  static func dismantleNSView(_ view: AgentCardAnchorView, coordinator: ()) {
    MainActor.assumeIsolated {
      for window in AgentCardWindow.live.elements { window.unregister(view) }
    }
  }
}

// MARK: The hosted view

/// The card's window's content: the open row's card, built afresh as its session, its row and
/// its workroom's status change, at its width and no taller than the screen.
private struct AgentCardRoot: View {
  let window: AgentCardWindow
  let presenter: AgentCardPresenter
  let list: AgentsList
  let model: AgentCardWindowModel
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .onChange(of: presenter.preview.screen, initial: true) { _, screen in
        // The last read of the open card's session, kept for when its link goes down.
        guard case .text(let text) = screen, let id = presenter.preview.session,
          id == presenter.openRow
        else { return }
        model.lastCapture = (id, text)
      }
      .onChange(of: presenter.openRow) { _, id in
        if model.lastCapture?.session != id { model.lastCapture = nil }
      }
  }

  @ViewBuilder private var content: some View {
    if let id = presenter.openRow, let row = list.rows.first(where: { $0.id == id }) {
      let session = AgentsDirectory.shared.session(id)
      let status = session.flatMap(AgentChanges.workroomRow(of:))
        .flatMap { VCSStatusService.shared.workroomStatuses[$0] }
      let card = AgentCard(
        row: row, session: session, workroomStatus: status,
        runningAgain: AgentsList.runningPlace(of: row, in: list.running))
      let isPeek = presenter.isPeek
      let onScreen: [String] =
        if case .needsYou(let request) = card.content { request.onScreen } else { [] }
      // A conversation the app keeps after its terminal ended has no screen to read.
      let screen =
        session == nil
        ? (isPeek ? AgentCardScreen.unavailable : .none)
        : AgentCardScreen.part(
          screen: presenter.preview.session == id ? presenter.preview.screen : .loading,
          lastCapture: model.lastCapture?.session == id ? model.lastCapture?.text : nil,
          isStale: card.isStale, tailLines: card.screenTailLines, isPeek: isPeek,
          onScreen: onScreen)
      let shape = RoundedRectangle(
        cornerRadius: AgentCardMetrics.cornerRadius, style: .continuous)
      AgentCardHeightLayout(
        width: isPeek ? AgentCardPlacement.peekWidth : AgentCardPlacement.cardWidth,
        maxHeight: model.maxHeight
      ) {
        AgentCardView(
          card: card, isPeek: isPeek, screen: screen,
          actions: AgentCardActions(
            goToTerminal: { window.goToTerminal(row) },
            answer: { window.answer($0, row: id) },
            openPullRequest: { window.openPullRequest($0) },
            togglePeek: { presenter.togglePeek() }),
          terminalHasEnded: session == nil)
      }
      .background(tokens.bg)
      .clipShape(shape)
      .overlay(shape.strokeBorder(tokens.border, lineWidth: 1))
      .background { AgentCardShadow(shape: shape) }
      .onGeometryChange(for: CGSize.self, of: \.size) { window.place($0) }
      .padding(AgentCardWindow.shadowMargin)
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Agent card")
      .accessibilityIdentifier(isPeek ? "agents.card.peek" : "agents.card")
      // VoiceOver hears all of it from the row; only a UI-test launch keeps it, for XCUITest.
      .accessibilityHidden(!AgentCardPanel.isExposed)
    }
  }
}

/// The card's drop shadow, as the Agents panel casts its own: the shape's shadow with the shape
/// punched out, drawn after the clip, since a borderless panel casts none.
private struct AgentCardShadow: View {
  let shape: RoundedRectangle

  var body: some View {
    shape
      .fill(Color.black)
      .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
      .compositingGroup()
      .mask {
        Rectangle()
          .padding(-AgentCardWindow.shadowMargin)
          .overlay { shape.blendMode(.destinationOut) }
          .compositingGroup()
      }
  }
}

/// Lays the card out at `width` and its own height, but no taller than `maxHeight`: a taller one
/// (a peek on a small screen) is laid out in `maxHeight`, where its screen gives up its top lines.
struct AgentCardHeightLayout: Layout {
  let width: CGFloat
  let maxHeight: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let card = subviews.first else { return .zero }
    let ideal = card.sizeThatFits(ProposedViewSize(width: width, height: nil))
    return CGSize(width: width, height: min(ideal.height, maxHeight))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(
      at: bounds.origin, anchor: .topLeading,
      proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
  }
}
