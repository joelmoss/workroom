import AppKit

/// Where the Agents view's agent card goes on screen (#922 stories 12–16, #925): trailing of the
/// sidebar, its top level with the row it describes, free to go past the window's edge but kept on
/// the screen. Near the bottom of the screen it moves up; with no room trailing of the sidebar it
/// flips to the sidebar's leading side; with no room on either, it stays on screen over the
/// sidebar. Pure, in AppKit's screen coordinates (y grows upwards), so `AgentCardPlacementTests`
/// pins every rule.
enum AgentCardPlacement {
  /// The sidebar's edges on screen.
  struct Sidebar: Equatable {
    let minX: CGFloat
    let maxX: CGFloat
  }

  /// Where a row is on screen, which the card is placed against.
  struct Anchor: Equatable {
    /// The row's top.
    let rowTop: CGFloat
    let sidebar: Sidebar
    /// The screen's visible frame.
    let visible: NSRect
  }

  /// Where the card's window stands for its open row.
  enum Standing: Equatable {
    /// Shown, against this place.
    case placed(Anchor)
    /// Hidden until its row is on screen to measure: ↓ is still scrolling it into view.
    case waiting
    /// Its row isn't on screen, and no scroll is bringing it: the card closes, rather than stay
    /// open unseen with Space and Esc acting on it.
    case gone
  }

  /// Where the card for row `open` stands. `placedRow` is the row the window was last placed
  /// for, at `current`; `measured` is where `open`'s row is now, nil when it isn't on screen;
  /// `settled` says a scroll the keyboard started has ended.
  ///
  /// A card keeps the place it opened at while its row moves (to another section after an
  /// answer), so nothing moves under the pointer; once a keyboard scroll settles it takes its
  /// row's place again. It never takes another row's place: a row not yet on screen waits.
  static func standing(
    open: UUID, placedRow: UUID?, current: Anchor?, measured: Anchor?, settled: Bool
  ) -> Standing {
    if placedRow == open, let current, !settled { return .placed(current) }
    if let measured { return .placed(measured) }
    return settled ? .gone : .waiting
  }

  /// The card's width, fixed so cards don't jump in width between rows.
  static let cardWidth: CGFloat = 380
  /// The peek's width.
  static let peekWidth: CGFloat = 600
  /// Between the sidebar's edge and the card.
  static let gap: CGFloat = 6
  /// The card's least distance from the visible frame's edges.
  static let screenMargin: CGFloat = 8

  /// The card's frame for content `size`, for a row whose top is at `rowTop`, beside `sidebar`, on
  /// a screen whose visible frame is `visible`. A card taller than the screen is cut to it.
  static func frame(size: CGSize, rowTop: CGFloat, sidebar: Sidebar, visible: NSRect) -> NSRect {
    let room = visible.insetBy(dx: screenMargin, dy: screenMargin)
    let width = min(size.width.rounded(.up), room.width)
    let height = min(size.height.rounded(.up), room.height)

    var x = sidebar.maxX + gap
    if x + width > room.maxX {
      let flipped = sidebar.minX - gap - width
      x = flipped >= room.minX ? flipped : room.maxX - width
    }

    let top = min(rowTop.rounded(), room.maxY)
    let y = max(top - height, room.minY)
    return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
  }
}
