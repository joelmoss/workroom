import DesignSystem
import SwiftUI

/// What a tab in the title bar's one row (flat tabs, #1005) shows besides its title: whose it is, on a
/// line above. Its program's icon is beside both lines, the size of the title's.
struct TwoLineTab: Equatable {
  /// The tab's width, every tab's in the row alike (`TabStripMetrics.flatTabWidth`).
  let width: CGFloat
  /// Its workroom's, project's or group's name. Nil for a standalone terminal, whose title is alone.
  var place: OpenTabsTabContext? = nil
  /// The state of the repository it is in, drawn only when it is in trouble: uncommitted changes are
  /// ordinary, and only `notes` says them. Nil when clean.
  var status: VCSStatusPresentation.StatusDot? = nil
  /// What the tooltip and VoiceOver add about that place: a root's branch, the repository's status.
  var notes: [String] = []

  /// The side of a program's logo: the height of the title's line.
  static let logoSide: CGFloat = 14
  /// The size of a symbol that stands for a program with no logo: the title's own.
  static let symbolSize: CGFloat = 11
  fileprivate static let horizontalPadding: CGFloat = 7
  /// The tab's corners, rounder than a strip's, as it is taller.
  static let cornerRadius: CGFloat = 10
  /// The two lines, with 4pt above and below them.
  static let height: CGFloat = 26 + 2 * 4
  /// The room above it, to the window's edge, and below it.
  static let topMargin: CGFloat = 6
  static let bottomMargin: CGFloat = 3
  /// The height the title bar needs for it, which `TitlebarAccessoryHost` gives it.
  static let barHeight = topMargin + height + bottomMargin
}

/// A `TwoLineTab` drawn: `icon` beside the place's name over `title`, and `marks`, what its program is
/// up to, at the right of the title's line.
struct TwoLineTabLayout<Icon: View, Title: View, Marks: View>: View {
  let tab: TwoLineTab
  let isActive: Bool
  let isHovered: Bool
  @ViewBuilder let icon: () -> Icon
  @ViewBuilder let title: () -> Title
  @ViewBuilder let marks: () -> Marks
  @Environment(\.themeTokens) private var tokens
  @Environment(\.glassAppearance) private var glass

  /// Whether the tab's fill is a wash over the row (`ThemeFill.tab`).
  private var isWashed: Bool { isActive ? glass.isGlass : isHovered }

  var body: some View {
    HStack(spacing: 8) {
      icon()
      TabLines {
        title()
        HStack(spacing: 5) { marks() }
        if let place = tab.place { name(place) }
      }
    }
    .padding(.horizontal, TwoLineTab.horizontalPadding)
    .frame(width: tab.width, height: TwoLineTab.height)
  }

  /// The title, its marks at the far end and, above them, the place's name if there is one, in all the
  /// width there is. The marks take what they need and the title is cut to the rest.
  private struct TabLines: Layout {
    private let gap: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
      let heights = subviews.map { $0.sizeThatFits(.unspecified).height }
      let name = heights.count > 2 ? heights[2] : 0
      return CGSize(
        width: proposal.replacingUnspecifiedDimensions().width, height: name + heights[0])
    }

    func placeSubviews(
      in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
      if subviews.count > 2 {
        subviews[2].place(
          at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
      }
      let marks = subviews[1].sizeThatFits(.unspecified).width
      let rest = ProposedViewSize(
        width: max(bounds.width - (marks > 0 ? marks + gap : 0), 0), height: nil)
      let height = subviews[0].sizeThatFits(.unspecified).height
      subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.maxY - height), proposal: rest)
      subviews[1].place(
        at: CGPoint(x: bounds.maxX, y: bounds.maxY - height / 2), anchor: .trailing,
        proposal: .unspecified)
    }
  }

  /// The project is fainter than the workroom, which tells more of them apart, and gives way first.
  private func name(_ place: OpenTabsTabContext) -> some View {
    HStack(spacing: 3) {
      if let project = place.project {
        Text(project).opacity(0.7)
        Text("/").opacity(0.7)
      }
      if case .text(let name) = place.name { Text(name).layoutPriority(1) }
      if let status = tab.status, status.semantic != .dirty {
        Image(systemName: status.symbol)
          .font(.system(size: 8))
          .foregroundStyle(status.semantic.color(tokens))
      }
    }
    .font(.system(size: 10))
    .foregroundStyle(isWashed ? tokens.tabPlaceWashed : tokens.tabPlace)
    .lineLimit(1)
    .truncationMode(.middle)
    // Cut to its new width at once, as the title is.
    .transaction { $0.animation = nil }
    // The tab is one element, whose label says the place and its status.
    .accessibilityHidden(true)
  }
}
