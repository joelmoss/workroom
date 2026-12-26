import DesignSystem
import SwiftUI

/// What a tab in the title bar's one row (flat tabs, #1005) shows besides its title: whose it is, on a
/// line above, and its program's icon in `style`, beside both lines.
struct TwoLineTab: Equatable {
  let style: FlatTabStyle
  /// Its workroom's, project's or group's name. Nil for a standalone terminal, whose title is alone.
  var place: OpenTabsTabContext? = nil
  /// The uncommitted changes or the trouble of the repository it is in. Nil when clean.
  var status: VCSStatusPresentation.StatusDot? = nil
  /// What the tooltip and VoiceOver add about that place: a root's branch, the repository's status.
  var notes: [String] = []

  /// The tab's height. The title bar is 32pt, and only a window toolbar makes it taller, which this
  /// window can't have (`WindowBackgroundThemer`), so it leaves 2pt above and below.
  static let height: CGFloat = 28

  /// How far the icon is from the tab's edges.
  var iconInset: CGFloat {
    switch style {
    case .fullIcon: 0
    case .insetIcon: 4
    }
  }

  var iconSide: CGFloat { Self.height - 2 * iconInset }

  /// The size of a symbol that stands for a program with no logo.
  var symbolSize: CGFloat {
    switch style {
    case .fullIcon: 13
    case .insetIcon: 10
    }
  }

  /// Where the line under a busy tab starts: clear of an icon that reaches the tab's bottom.
  var underlineStart: CGFloat {
    switch style {
    case .fullIcon: iconSide + 6
    case .insetIcon: 6
    }
  }

  /// The icon's corners: the tab's own where it fills that end, its own where it doesn't.
  fileprivate var iconShape: UnevenRoundedRectangle {
    switch style {
    case .fullIcon:
      UnevenRoundedRectangle(
        topLeadingRadius: Radius.s, bottomLeadingRadius: Radius.s, style: .continuous)
    case .insetIcon:
      UnevenRoundedRectangle(
        topLeadingRadius: 4, bottomLeadingRadius: 4, bottomTrailingRadius: 4, topTrailingRadius: 4,
        style: .continuous)
    }
  }
}

/// A `TwoLineTab` drawn: `icon` beside the place's name over `title`.
struct TwoLineTabLayout<Icon: View, Title: View>: View {
  let tab: TwoLineTab
  /// The most room the place's name takes, as the title's.
  let maxTitle: CGFloat
  @ViewBuilder let icon: () -> Icon
  @ViewBuilder let title: () -> Title
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: 0) {
      icon()
        .frame(width: tab.iconSide, height: tab.iconSide)
        .background(tokens.surface)
        .clipShape(tab.iconShape)
        .padding(tab.iconInset)
      // Closer than the two lines' own leading, which the tab has no height for.
      VStack(alignment: .leading, spacing: -1) {
        if let place = tab.place { name(place) }
        title()
      }
      .padding(.leading, tab.style == .fullIcon ? 7 : 3)
      .padding(.trailing, 10)
    }
    .frame(height: TwoLineTab.height)
  }

  /// The project gives way before the workroom, which tells more of them apart.
  private func name(_ place: OpenTabsTabContext) -> some View {
    HStack(spacing: 3) {
      if let status = tab.status {
        Image(systemName: status.symbol)
          .font(.system(size: status.semantic == .dirty ? 5 : 8))
          .foregroundStyle(status.semantic.color(tokens))
      }
      if let project = place.project {
        Text(project)
        Text("/").opacity(0.6)
      }
      if case .text(let name) = place.name { Text(name).layoutPriority(1) }
    }
    .font(.system(size: 10))
    .foregroundStyle(tokens.tabPlace)
    .lineLimit(1)
    .truncationMode(.middle)
    .hugging(upTo: maxTitle)
    // Cut to its new width at once, as the title is.
    .transaction { $0.animation = nil }
    // The tab is one element, whose label says the place and its status.
    .accessibilityHidden(true)
  }
}
