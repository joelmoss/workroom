import XCTest

extension XCUIElement {
  /// Scroll the scroll view that holds this element until the element's centre is inside the
  /// scroll view's frame, and return whether it got there. A missing scroll view or a failed reveal
  /// fails the test here, so a caller does not click an element that is still out of view.
  ///
  /// Needed because the Changes panel shares the fixture window's height with History and Pull
  /// Request, leaving its scroll view roughly 190pt tall: the fourth file row is below the visible
  /// area. XCUITest still reports such a row as existing and hittable, and a click on it lands on
  /// whatever sits at those screen coordinates, so nothing opens and nothing says why (#269).
  @discardableResult
  func scrollIntoView(in app: XCUIApplication, maxScrolls: Int = 10) -> Bool {
    let holder = app.scrollViews.containing(.any, identifier: identifier).firstMatch
    guard holder.exists else {
      XCTFail("no scroll view holds \(identifier), so it cannot be scrolled into view")
      return false
    }
    /// How far the element's centre is outside the scroll view's frame; 0 once it is inside.
    func distance() -> CGFloat {
      let y = frame.midY
      return y < holder.frame.minY ? holder.frame.minY - y : max(0, y - holder.frame.maxY)
    }
    var delta: CGFloat = 40
    for _ in 0..<maxScrolls where distance() > 0 {
      let before = distance()
      holder.scroll(byDeltaX: 0, deltaY: delta)
      // The sign of `deltaY` is not something to guess: if that scroll moved the element away,
      // the next one goes the other way.
      if distance() >= before { delta = -delta }
    }
    let revealed = distance() == 0
    XCTAssertTrue(revealed, "could not scroll \(identifier) into view in \(maxScrolls) scrolls")
    return revealed
  }

  /// Scroll `scrollView` until this element exists and its centre is inside it, and return whether
  /// it got there. `fullyVisible` also requires both vertical edges to be inside the scroll view.
  /// For a `LazyVStack`, which builds a row only once it nears the visible area, so a
  /// row out of view may not exist until the list scrolls towards it. A negative `deltaY` scrolls
  /// down (`HistoryStressUITests`).
  @discardableResult
  func scrollIntoExistence(
    scrolling scrollView: XCUIElement, maxScrolls: Int = 30, fullyVisible: Bool = false
  ) -> Bool {
    // Every scroll costs a snapshot of the app's whole tree to see where things went, so the
    // scrolls are few and long. Until the element is built, whole sweeps a page at a time down,
    // then up: a page is under the view's height, so no row can pass the view between two looks.
    // Once it is built, straight to just inside the edge it comes in from, at most a page at a
    // time. Never to the middle: a scroll leaves the pointer at the view's centre, so a row
    // brought there is hovered, and a hovered row can show other controls (an ended agent row
    // shows Resume in place of its time). Whole sweeps rather than `scrollIntoView`'s turn back
    // whenever a scroll did not bring it nearer: a list still settling from the last scroll reads
    // as no nearer, and the turns then cancel out.
    let view = scrollView.frame
    let page = max(60, view.height * 0.8)
    func inView() -> Bool {
      guard exists else { return false }
      let row = frame
      if fullyVisible { return row.minY >= view.minY && row.maxY <= view.maxY }
      return row.midY > view.minY && row.midY < view.maxY
    }
    for sweep: CGFloat in [-1, 1] {
      for _ in 0..<maxScrolls {
        if inView() { return true }
        var delta = sweep * page
        if exists {
          let row = frame
          // Below the view scrolls down (negative), above it up, until the whole row is in.
          let inset = min(row.height / 2 + 8, view.height / 4)
          let below = row.midY - (view.maxY - inset)
          let above = (view.minY + inset) - row.midY
          delta = below > 0 ? -min(page, below) : min(page, max(1, above))
        }
        scrollView.scroll(byDeltaX: 0, deltaY: delta)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
      }
    }
    let revealed = inView()
    XCTAssertTrue(revealed, "\(self) never scrolled into view, \(maxScrolls) scrolls each way")
    return revealed
  }

  /// Click a sidebar row's trailing mark (its run control, its waiting hand) as a pointer reaches
  /// it: hover first, so the row's hover controls take the trailing column and the mark slides one
  /// slot left (`SidebarHoverTrailing`, 59cdd570), then click the mark where it settled. A bare
  /// `click()` jumps the pointer onto the mark at rest; the mark slides out from under it and the
  /// click lands on the row, which lists its terminals instead. The pointer goes by coordinate: an
  /// element's own `hover()` and `click()` scroll it into view first, and a row that moves lets go
  /// of its hover, so the mark slides back under the pointer.
  func clickWhereHoverSettlesIt(timeout: TimeInterval = 3) {
    // Resolved on each use, so it is wherever the element is by then.
    var center: XCUICoordinate { coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
    let rest = frame
    center.hover()
    var last = rest
    var settled = false
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
      let now = frame
      if now != rest, now == last {
        settled = true
        break
      }
      last = now
    }
    XCTAssertTrue(settled, "hovering its row never slid \(identifier) \(label) over: \(frame)")
    center.click()
  }
}
