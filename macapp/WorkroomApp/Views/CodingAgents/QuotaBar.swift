import DesignSystem
import SwiftUI

/// A track with a filled portion (usage) and a marker pin (the sustainable-pace point), drawn at two
/// scales: the popover's full-width rows and the window footer's compact meters (issue #168).
///
/// ```
/// 0%                          used%                        100%
/// ├────────────────────────────┤                             ┤
/// ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░  fill (severity) on track (border)
///                  █                                          pace pin at elapsed%, fgMuted
///                  └ offset = width × pct/100 − haloWidth/2
/// ```
///
/// Three colour decisions, each of them a correction rather than a preference:
///
/// - **The fill is severity-colored, not one constant tint.** The footer shows bars without text, so
///   the fill is the only place a deficit is visible there, and both surfaces read the same rule
///   from `QuotaBar.fill(for:_:)`, so a window can't be amber in the footer and plain in the
///   popover. On pace is `success`, not `accent`: the bar uses the app's one traffic-light scheme.
/// - **The track is `border` (fg @ 0.12), not `surface` (fg @ 0.08).** `surface` on the footer's
///   `panel` ground is fainter than a hairline divider and barely above `hover`'s deliberate wash,
///   which at compact height read as no track at all — leaving a fill you couldn't see the extent of.
/// - **The pin's gap is a real knockout, not a painted-over patch.** Painting a colour means the
///   caller has to guess its own ground: the footer's meter paints `hover` behind itself while
///   hovered, and the popover sits on system material. `.blendMode(.destinationOut)` inside a
///   `.compositingGroup()` erases instead, so the gap is correct on every ground.
///
/// The pin itself is neutral (`fgMuted`), since the fill already carries the severity.
///
/// Takes an explicit `width` rather than reading one from a `GeometryReader`: a `.popover`'s content
/// view computes its own preferred size once at presentation time, and a `GeometryReader` anywhere in
/// that tree throws that computation off — it reported an intrinsic size too short to hold this row's
/// caption text, which then rendered truncated instead of wrapped.
struct QuotaBar: View {
  let usedPercentage: Double
  let markerPercentage: Double
  let fill: Color
  let width: CGFloat
  /// Scales the two HORIZONTAL marker constants for the footer's short bars. Heights are untouched:
  /// the footer is a fixed 28pt whose content height is already set by its 11pt font, so a 12pt
  /// marker neither clips nor grows anything. The widths do need it: on the narrowest footer bar a
  /// 6pt halo would be a quarter of the whole track, and measuring a first pass at 4pt showed it
  /// swallowing the entire gap between the fill's edge and the pin — leaving a pin that no longer
  /// showed which side of sustainable pace the window was on.
  var compact: Bool = false
  /// Off for a window with no known pace.
  var showsMarker: Bool = true

  /// The one place a `PaceSeverity` becomes a colour, shared by the footer meters and the popover
  /// rows so the two cannot disagree about the same window.
  static func fill(for severity: PaceSeverity, _ tokens: ThemeTokens) -> Color {
    switch severity {
    case .onPace: return tokens.success
    case .warning: return tokens.warning
    case .critical: return tokens.failure
    }
  }

  @Environment(\.themeTokens) private var tokens
  private let trackHeight: CGFloat = 6
  /// Taller than the track, so the marker reads as a pin planted on it rather than another band of
  /// the bar's own color.
  private let markerHeight: CGFloat = 12
  private var markerHaloWidth: CGFloat { compact ? 2.5 : 6 }
  private var markerLineWidth: CGFloat { compact ? 1.5 : 2.5 }

  /// Where the pin's centre sits along the track.
  private var markerCenter: CGFloat { width * CGFloat(markerPercentage / 100) }

  var body: some View {
    ZStack(alignment: .leading) {
      Capsule().fill(tokens.border).frame(width: width, height: trackHeight)
      Capsule()
        .fill(fill)
        .frame(width: width * CGFloat(usedPercentage / 100), height: trackHeight)
      // Erases the track and fill beneath it rather than painting over them, so the gap reads the
      // same whether the pin lands on the filled or the empty portion, on any background.
      if showsMarker {
        Capsule()
          .frame(width: markerHaloWidth, height: markerHeight)
          .offset(x: max(0, markerCenter - markerHaloWidth / 2))
          .blendMode(.destinationOut)
      }
    }
    // Required for `.destinationOut`: it composites against the group, not the whole window.
    .compositingGroup()
    // The pin itself goes OUTSIDE the group, or the knockout would erase it too.
    .overlay(alignment: .leading) {
      if showsMarker {
        Capsule()
          .fill(tokens.fgMuted)
          .frame(width: markerLineWidth, height: markerHeight)
          .offset(x: max(0, markerCenter - markerLineWidth / 2))
      }
    }
    .frame(height: markerHeight)
  }
}
