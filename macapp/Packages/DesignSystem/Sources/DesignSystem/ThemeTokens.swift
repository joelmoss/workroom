import AppKit
import SwiftUI

/// A snapshot of every derived UI colour for the active theme, computed once per theme change from
/// the resolved palette (see `ThemeService.applyActiveTheme`). One bg + fg + palette drives the
/// whole chrome: foreground alpha variants give muted/dim text and the faint surface/border/hover
/// fills, the accent comes from `palette[4]` (each theme's signature colour — see issue #36 review).
///
/// SwiftUI views read these via `@Environment(\.themeTokens)`, which every SwiftUI root injects so
/// they repaint on a theme change. AppKit / non-SwiftUI sites (terminal focus border, dim scrim)
/// read `ThemeService.shared.tokens` and refresh on `.themeDidChange`.
///
/// Derivation mirrors muxy's `MuxyTheme.Snapshot`. When no theme resolves (first launch before a
/// theme is applied, or a deleted file), the fallbacks are the macOS system colours, so the chrome
/// degrades to the pre-theming native look rather than crashing.
public struct ThemeTokens: Sendable {
  // Bases.
  public let nsBg: NSColor
  public let nsFg: NSColor
  public let bg: Color
  public let fg: Color
  // The chrome panel surrounding the terminals (tab bar, pane gutters, title bar): the theme
  // background nudged slightly toward the foreground, so the panel reads as a distinct surface from
  // the terminals themselves (subtly lighter in dark themes, darker in light) without breaking the
  // overall blend.
  public let panel: Color
  public let nsPanel: NSColor
  // `panel` as a wash: a colour near `fg` at `panelWashAlpha` that, composited over `bg`, is exactly
  // `panel` (`washColor`). Glass (#725) draws the chrome with it over a window whose own background
  // is already `bg`.
  public let panelWash: Color
  public let nsPanelWash: NSColor
  /// `panelWash`'s alpha: the share of `fg` that, composited over `bg`, comes closest to `panel`.
  /// Not `panelFraction` itself: `NSColor.blended` doesn't blend in the sRGB values the screen
  /// composites with, so on a dark theme `panel` lands nearer 7.6% of the way to `fg`, and a 5.5%
  /// `fg` wash drew the Glass cards visibly darker than the panel. On a coloured theme no single
  /// alpha of `fg` hits all three channels, so the wash's colour is solved per channel too.
  public let panelWashAlpha: CGFloat
  /// How far `panel` is blended from `bg` toward `fg` (`NSColor.blended(withFraction:of:)`).
  public static let panelFraction: CGFloat = 0.055
  public let fgMuted: Color  // fg @ 0.65 — secondary text
  public let fgDim: Color  // fg @ 0.40 — tertiary text / placeholders
  public let surface: Color  // fg @ 0.08 — raised row / panel fill
  public let border: Color  // fg @ 0.12 — hairline dividers
  public let hover: Color  // fg @ 0.06 — hover wash
  public let tabHover: Color  // fg @ 0.10 — a tab under the pointer
  // fg @ `tabActiveAlpha` — selected tab fill: distinctly stronger than hover/surface
  public let tabActive: Color
  private static let tabActiveAlpha: CGFloat = 0.16
  /// The line after an idle tab: stronger than `border`, which is too faint to say on its own where
  /// a tab ends.
  public let tabDivider: Color  // fg @ 0.25
  /// The workroom's name above a tab's title, quieter than the title yet readable on a tab at rest or
  /// selected: the faintest `fg` from 0.65 up that clears 4.5:1 on both `tabGrounds`.
  public let tabPlace: Color
  /// The same on a tab with a wash over the row (`tabHover`, `tabActive`), which takes contrast away.
  public let tabPlaceWashed: Color
  // Opaque changed-file row fills (issue #93). Baked solid (panel blended toward fg / accent) rather
  // than a translucent wash, so a row's highlight and the hover toolbar painted over it are the exact
  // same colour — a wash double-composites over the toolbar's own backing and never matches.
  public let rowHover: Color  // panel + 6% fg, opaque
  public let rowSelection: Color  // panel + 22% accent, opaque

  // Accent (palette[4]).
  public let accent: Color
  public let nsAccent: NSColor
  public let accentSoft: Color  // accent @ 0.10 — selection wash
  public let accentForeground: Color  // black/white for legibility on the accent
  // The traffic-light trio below (warning, failure, success, plus conflict) is every status colour in
  // the app, each made readable on `statusGrounds`.
  public let warning: Color  // palette[3] (yellow), else palette[11], else system yellow
  // NSColor form of `warning`, for a contrast check (see `nsDiffAddFg` for why never `NSColor(_:)`).
  public let nsWarning: NSColor
  // palette[1] (red) — run-command failure (icon + toast); a distinct token from `warning`.
  public let failure: Color
  public let nsFailure: NSColor
  // palette[2] (green) — a finished step's tick; plain system green is hard to make out on some themes.
  public let success: Color
  public let nsSuccess: NSColor
  // A VCS conflict needs its OWN token: `warning` is already the modified/renamed colour and
  // `failure` is deletion's, so reusing either makes "needs resolving" read as "changed" or
  // "removed" (the state the Changes panel used to conflate). Orange — the hue
  // `DiffViewer`/`ChangesetDetailView` already use for conflicts — has no ANSI slot, so it's mixed
  // from the palette's red + yellow to stay theme-derived like every other token.
  public let conflict: Color
  public let nsConflict: NSColor
  // A program status mark whose host's link is down: secondary text, made readable (3:1) on every
  // surface such a mark sits on (`programStatusGrounds`), toward `fg` where muted text is too faint.
  public let disconnected: Color
  public let nsDisconnected: NSColor

  // Diff / VCS semantics (palette green/red/cyan).
  public let diffAddFg: Color
  public let diffRemoveFg: Color
  // NSColor forms of the two diff foregrounds. Present so a contrast check never has to round-trip a
  // SwiftUI `Color` back through `NSColor(_:)`: that yields a lazily-resolved, SwiftUI-backed NSColor
  // whose `usingColorSpace` returns nil outside a view update, and re-wrapping THAT in a `Color`
  // crashes in `Color._apply` during layout. Always start from the source NSColor.
  public let nsDiffAddFg: NSColor
  public let nsDiffRemoveFg: NSColor
  public let diffHunkFg: Color
  public let diffAddBg: Color
  public let diffRemoveBg: Color
  public let diffHunkBg: Color
  // Intra-line (character-level) change emphasis: a deeper tint drawn behind just the characters
  // that changed within a replaced line, over the flat `diffAddBg`/`diffRemoveBg` line tint.
  public let diffAddEmphasisBg: Color
  public let diffRemoveEmphasisBg: Color

  // Syntax highlighting (tree-sitter diff highlighting, phase 1). A small sub-palette derived from
  // the ANSI `palette` — the same source as `diffAddFg`/etc., so highlight colours match the
  // terminal's. `syntaxColor(forCapture:onAddedBackground:)` resolves a tree-sitter capture name to
  // a colour; `nsAddBackgroundOpaque` is the opaque colour an added line composites to (theme bg +
  // the green add tint), used by the contrast guard so token colours stay legible on the tint.
  public let syntaxByCategory: [SyntaxCategory: NSColor]
  public let nsAddBackgroundOpaque: NSColor

  /// The coarse grouping a tree-sitter highlight capture maps to. We colour by category (≈12) rather
  /// than per-capture (hundreds, grammar-specific) — `category(for:)` collapses any capture name.
  public enum SyntaxCategory: String, CaseIterable, Sendable {
    case keyword, function, type, namespace, constant, number, string, comment, variable, property,
      tag, attribute, punctuation, escape
  }

  // Focused-pane border + unfocused-pane scrim (issue #23 follow-up).
  public let focused: Color
  public let terminalDim: Color

  // Workroom-split group fills (issue #110): the raised card behind a split member. The focused member
  // is tinted by the accent so focus reads as a colour, not just a border; the rest take a faint neutral
  // lift. Dedicated tokens (not the `hover`/`accentSoft` washes) so the group treatment can be tuned
  // without dragging hover/selection along with it.
  public let splitGroupFill: Color  // fg @ 0.06 — unfocused member's raised fill
  public let splitGroupFocusedFill: Color  // accent @ 0.10 — focused member's accent-tinted fill

  public let colorScheme: ColorScheme

  /// Resolve a parsed theme (or fall back to system colours) into the full token set.
  public init(
    preview: ThemePreview?,
    fallbackBackground: NSColor = .textBackgroundColor,
    fallbackForeground: NSColor = .textColor
  ) {
    let palette = preview?.palette ?? []
    func p(_ index: Int) -> NSColor? { palette.indices.contains(index) ? palette[index] : nil }

    let bgColor = preview?.background ?? fallbackBackground
    let fgColor = preview?.foreground ?? fallbackForeground
    let accentColor = p(4) ?? .controlAccentColor

    nsBg = bgColor
    nsFg = fgColor
    bg = Color(nsColor: bgColor)
    fg = Color(nsColor: fgColor)
    let panelColor =
      bgColor.usingColorSpace(.sRGB)?
      .blended(withFraction: Self.panelFraction, of: fgColor.usingColorSpace(.sRGB) ?? fgColor)
      ?? bgColor
    nsPanel = panelColor
    panel = Color(nsColor: panelColor)
    panelWashAlpha = Self.washAlpha(from: bgColor, to: fgColor, giving: panelColor)
    nsPanelWash =
      Self.washColor(over: bgColor, alpha: panelWashAlpha, giving: panelColor)
      ?? fgColor.withAlphaComponent(panelWashAlpha)
    panelWash = Color(nsColor: nsPanelWash)
    fgMuted = Color(nsColor: fgColor.withAlphaComponent(0.65))
    fgDim = Color(nsColor: fgColor.withAlphaComponent(0.40))
    surface = Color(nsColor: fgColor.withAlphaComponent(0.08))
    border = Color(nsColor: fgColor.withAlphaComponent(0.12))
    hover = Color(nsColor: fgColor.withAlphaComponent(0.06))
    tabHover = Color(nsColor: fgColor.withAlphaComponent(0.10))
    tabActive = Color(nsColor: fgColor.withAlphaComponent(Self.tabActiveAlpha))
    tabDivider = Color(nsColor: fgColor.withAlphaComponent(0.25))
    let placeAlpha = Self.tabPlaceAlpha(bg: bgColor, panel: panelColor, fg: fgColor)
    tabPlace = Color(nsColor: fgColor.withAlphaComponent(placeAlpha))
    let washedAlpha = Self.tabPlaceAlpha(
      bg: bgColor, panel: panelColor, fg: fgColor, washed: true)
    tabPlaceWashed = Color(nsColor: fgColor.withAlphaComponent(washedAlpha))
    let fgSRGB = fgColor.usingColorSpace(.sRGB) ?? fgColor
    let accentSRGB = accentColor.usingColorSpace(.sRGB) ?? accentColor
    rowHover = Color(nsColor: panelColor.blended(withFraction: 0.06, of: fgSRGB) ?? panelColor)
    rowSelection = Color(
      nsColor: panelColor.blended(withFraction: 0.22, of: accentSRGB) ?? panelColor)

    accent = Color(nsColor: accentColor)
    nsAccent = accentColor
    accentSoft = Color(nsColor: accentColor.withAlphaComponent(0.10))
    accentForeground = Color(nsColor: Self.contrastingForeground(for: accentColor))
    // The traffic-light colours are the theme's own, darkened (or lightened on a dark theme) until
    // each clears 3:1 on every themed surface: as defined, 70 of them across 35 bundled families
    // were under it, mostly yellows on light themes. Toward black or white, not fg: a tinted fg
    // pulls the hue with it (iTerm2 Solarized Light's grey-teal turned its warning into its green).
    let statusGrounds = Self.statusGrounds(
      bg: bgColor, panel: panelColor, fg: fgColor, accent: accentColor)
    let statusTarget: NSColor =
      Self.luminance(of: fgColor) > Self.luminance(of: bgColor) ? .white : .black
    func status(_ color: NSColor) -> NSColor {
      Self.legible(color, on: statusGrounds, towards: statusTarget)
    }
    // Some themes put a non-yellow in slot 3 (Night Owl's is lime, next to its green "added"), which
    // makes a warning read as fine; their bright yellow (slot 11) usually is one.
    let yellow = [p(3), p(11)].compactMap { $0 }.first(where: Self.isWarningHue) ?? .systemYellow
    nsWarning = status(yellow)
    warning = Color(nsColor: nsWarning)
    // ANSI colour 1 is red — the run-failure signal (chip + workroom dot + toast all share it). Same
    // palette slot as `diffRemoveFg`'s red, but a distinct semantic token so the two can't drift.
    nsFailure = status(p(1) ?? .systemRed)
    failure = Color(nsColor: nsFailure)
    nsSuccess = status(p(2) ?? .systemGreen)
    success = Color(nsColor: nsSuccess)
    // Orange = the palette's red blended halfway toward its yellow (no ANSI orange exists); falls
    // back to the system orange when a theme defines no palette.
    let conflictColor: NSColor = {
      guard let red = p(1)?.usingColorSpace(.sRGB), let yellow = yellow.usingColorSpace(.sRGB)
      else { return .systemOrange }
      return red.blended(withFraction: 0.5, of: yellow) ?? .systemOrange
    }()
    nsConflict = status(conflictColor)
    conflict = Color(nsColor: nsConflict)
    let muted =
      (panelColor.usingColorSpace(.sRGB) ?? panelColor)
      .blended(withFraction: 0.65, of: fgSRGB) ?? fgSRGB
    nsDisconnected = Self.legible(
      muted,
      on: Self.programStatusGrounds(
        bg: bgColor, panel: panelColor, fg: fgColor, accent: accentColor),
      towards: fgSRGB)
    disconnected = Color(nsColor: nsDisconnected)

    let addColor = p(2) ?? .systemGreen
    let removeColor = p(1) ?? .systemRed
    let hunkColor = p(6) ?? accentColor
    diffAddFg = Color(nsColor: addColor)
    diffRemoveFg = Color(nsColor: removeColor)
    nsDiffAddFg = addColor
    nsDiffRemoveFg = removeColor
    diffHunkFg = Color(nsColor: hunkColor)
    diffAddBg = Color(nsColor: addColor.withAlphaComponent(0.16))
    diffRemoveBg = Color(nsColor: removeColor.withAlphaComponent(0.16))
    diffHunkBg = Color(nsColor: hunkColor.withAlphaComponent(0.10))
    diffAddEmphasisBg = Color(nsColor: addColor.withAlphaComponent(0.40))
    diffRemoveEmphasisBg = Color(nsColor: removeColor.withAlphaComponent(0.40))

    // The opaque colour an added line's row composites to (theme bg + the 16% green tint) — the
    // background the contrast guard checks token colours against.
    nsAddBackgroundOpaque =
      bgColor.usingColorSpace(.sRGB)?
      .blended(withFraction: 0.16, of: addColor.usingColorSpace(.sRGB) ?? addColor) ?? bgColor

    // Capture → colour, derived from the ANSI palette so highlight colours track the terminal's
    // signature hues (and recompute on theme change with everything else). Falls back to system
    // colours when a theme defines no palette.
    let comment = fgColor.withAlphaComponent(0.45)
    syntaxByCategory = [
      .keyword: p(5) ?? .systemPurple,  // magenta
      .function: p(4) ?? .systemBlue,
      .type: p(3) ?? .systemYellow,
      .namespace: p(3) ?? .systemYellow,
      .constant: p(6) ?? .systemTeal,  // cyan
      .number: p(6) ?? .systemTeal,
      .string: p(2) ?? .systemGreen,
      .comment: comment,
      .variable: fgColor,
      .property: p(4) ?? .systemBlue,
      .tag: p(1) ?? .systemRed,
      .attribute: p(3) ?? .systemYellow,
      .punctuation: fgColor.withAlphaComponent(0.65),
      .escape: p(6) ?? .systemTeal,
    ]

    // The unfocused-pane scrim is the terminal's own background, so it's invisible *over* the
    // background and only washes the pane's text toward it (issue #23 follow-up). The focus border is
    // the SAME hairline as an unfocused pane (`border`, fg @ 0.12), just a little darker — so the
    // focused pane reads as "the focused one" without a heavy extra ring around it.
    terminalDim = Color(nsColor: bgColor)
    focused = Color(nsColor: fgColor.withAlphaComponent(0.3))
    splitGroupFill = Color(nsColor: fgColor.withAlphaComponent(0.06))
    splitGroupFocusedFill = Color(nsColor: accentColor.withAlphaComponent(0.10))

    // `perceivedBrightness`, not `luminance`: this is "does the background look light", which is the
    // encoded value. WCAG luminance is not perceptual — mid-grey linearizes to 0.216, so a threshold of
    // 0.5 against it would classify visibly light backgrounds as dark.
    colorScheme = Self.perceivedBrightness(of: bgColor) > 0.5 ? .light : .dark
  }

  /// WCAG relative luminance, 0…1 — sRGB components **linearized** first, then weighted (Rec. 709).
  ///
  /// The linearization is the whole point, and this function did not do it until it was measured against
  /// the bundled themes. Weighting the gamma-encoded components directly inflates every dark colour
  /// (`#2E3440` reads 0.20 instead of 0.033), which collapses the ratio between a dark background and
  /// light text: the rail's 13pt name measured under 4.5:1 for **43 of 56** bundled themes by that
  /// formula and for **4** by this one, and the switcher's "this theme can't be read, drop the material"
  /// fallback was firing for 38 themes that are perfectly legible. Every floor in the app is stated in
  /// WCAG terms, so the metric has to actually be WCAG.
  ///
  /// For "is this colour light or dark to look at" use `perceivedBrightness` instead — that question is
  /// about the encoded value, not about contrast.
  public static func luminance(of color: NSColor) -> CGFloat {
    guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
    func linear(_ component: CGFloat) -> CGFloat {
      component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent)
      + 0.0722 * linear(srgb.blueComponent)
  }

  /// The gamma-encoded, non-linearized weighting — a proxy for *apparent* brightness, not contrast.
  ///
  /// Kept as its own function because light/dark classification genuinely wants this: a theme background
  /// is "light" when it looks light, and WCAG luminance is deliberately not perceptual (mid-grey
  /// `#808080` is 0.216 linearized, which would read as a dark background). This is exactly the formula
  /// `luminance` used to be, so `colorScheme` behaves as it always has.
  public static func perceivedBrightness(of color: NSColor) -> CGFloat {
    guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
    return 0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent
  }

  /// The alpha `a` at which `fg` composited over `bg` (`a·fg + (1−a)·bg`, per sRGB channel, as the
  /// screen composites) comes closest to `target`, by least squares over the three channels.
  /// `panelFraction` when `fg` and `bg` are too close to tell apart.
  public static func washAlpha(from bg: NSColor, to fg: NSColor, giving target: NSColor) -> CGFloat
  {
    guard let b = bg.usingColorSpace(.sRGB), let f = fg.usingColorSpace(.sRGB),
      let t = target.usingColorSpace(.sRGB)
    else { return panelFraction }
    let d = [
      f.redComponent - b.redComponent, f.greenComponent - b.greenComponent,
      f.blueComponent - b.blueComponent,
    ]
    let n = [
      t.redComponent - b.redComponent, t.greenComponent - b.greenComponent,
      t.blueComponent - b.blueComponent,
    ]
    let dd = zip(d, d).map(*).reduce(0, +)
    guard dd > 1e-6 else { return panelFraction }
    return min(max(zip(n, d).map(*).reduce(0, +) / dd, 0), 1)
  }

  /// What a tab's text is on: the selected tab's `bg`, and the row's `panel`, which shows through one
  /// at rest. `washed`: `panel` under the stronger of the two tab washes, `tabActive`.
  public static func tabGrounds(bg: NSColor, panel: NSColor, fg: NSColor, washed: Bool)
    -> [NSColor]
  {
    guard washed else { return [bg, panel] }
    let fg = fg.usingColorSpace(.sRGB) ?? fg
    return [panel.usingColorSpace(.sRGB)?.blended(withFraction: tabActiveAlpha, of: fg) ?? panel]
  }

  /// The alpha of `tabPlace`, or of `tabPlaceWashed`.
  public static func tabPlaceAlpha(
    bg: NSColor, panel: NSColor, fg: NSColor, washed: Bool = false
  ) -> CGFloat {
    tabGrounds(bg: bg, panel: panel, fg: fg, washed: washed)
      .map { readableAlpha(of: fg, over: $0, from: 0.65) }
      .max() ?? 1
  }

  /// The least alpha from `start` up, in steps of 0.05, at which `fg` over `ground` clears `target`
  /// as the screen composites it. 1 where even solid `fg` doesn't.
  public static func readableAlpha(
    of fg: NSColor, over ground: NSColor, from start: CGFloat, target: CGFloat = 4.5
  ) -> CGFloat {
    guard let f = fg.usingColorSpace(.sRGB), let g = ground.usingColorSpace(.sRGB) else {
      return start
    }
    func composited(_ alpha: CGFloat) -> NSColor {
      func channel(_ f: CGFloat, _ g: CGFloat) -> CGFloat { alpha * f + (1 - alpha) * g }
      return NSColor(
        srgbRed: channel(f.redComponent, g.redComponent),
        green: channel(f.greenComponent, g.greenComponent),
        blue: channel(f.blueComponent, g.blueComponent), alpha: 1)
    }
    var alpha = start
    while alpha < 1, contrastRatio(composited(alpha), ground) < target {
      alpha = min(alpha + 0.05, 1)
    }
    return alpha
  }

  /// The colour that, at `alpha` over `bg` (`alpha·c + (1−alpha)·bg` per sRGB channel), gives
  /// `target`: `bg + (target − bg) / alpha` in each channel, clamped to the gamut. Nil when `alpha` is
  /// too small to carry the difference.
  public static func washColor(over bg: NSColor, alpha: CGFloat, giving target: NSColor) -> NSColor?
  {
    guard alpha > 0.001, let b = bg.usingColorSpace(.sRGB), let t = target.usingColorSpace(.sRGB)
    else { return nil }
    func channel(_ b: CGFloat, _ t: CGFloat) -> CGFloat { min(max(b + (t - b) / alpha, 0), 1) }
    return NSColor(
      srgbRed: channel(b.redComponent, t.redComponent),
      green: channel(b.greenComponent, t.greenComponent),
      blue: channel(b.blueComponent, t.blueComponent), alpha: alpha)
  }

  /// The themed surfaces a status colour sits on: a sidebar row, the rail, an idle tab and the
  /// footer (`panel`), a selected sidebar row (`surface` over `panel`), a selected Changes or
  /// History row (`rowSelection`, where the change badges are read) and the active tab (`bg`).
  public static func statusGrounds(bg: NSColor, panel: NSColor, fg: NSColor, accent: NSColor)
    -> [NSColor]
  {
    let panel = panel.usingColorSpace(.sRGB) ?? panel
    let fg = fg.usingColorSpace(.sRGB) ?? fg
    let accent = accent.usingColorSpace(.sRGB) ?? accent
    return [
      panel, panel.blended(withFraction: 0.08, of: fg) ?? panel,
      panel.blended(withFraction: 0.22, of: accent) ?? panel, bg,
    ]
  }

  /// The `statusGrounds` a program status mark sits on: all but the selected Changes or History
  /// row, which shows none.
  public static func programStatusGrounds(bg: NSColor, panel: NSColor, fg: NSColor, accent: NSColor)
    -> [NSColor]
  {
    let grounds = statusGrounds(bg: bg, panel: panel, fg: fg, accent: accent)
    return [grounds[0], grounds[1], grounds[3]]
  }

  /// `color` blended toward `fg` in 10% steps until it clears 3:1 on every ground. A colour that
  /// already does comes back as-is, so a dynamic system fallback keeps following the appearance.
  public static func legible(_ color: NSColor, on grounds: [NSColor], towards fg: NSColor)
    -> NSColor
  {
    guard let start = color.usingColorSpace(.sRGB), let fg = fg.usingColorSpace(.sRGB),
      grounds.contains(where: { contrastRatio(start, $0) < 3 })
    else {
      return color
    }
    var current = start
    var fraction: CGFloat = 0
    while grounds.contains(where: { contrastRatio(current, $0) < 3 }), fraction < 1 {
      fraction += 0.1
      current = start.blended(withFraction: fraction, of: fg) ?? start
    }
    return current
  }

  /// `color` made readable on `panel` washed with `color` itself at each of `washes`, for text drawn
  /// over a tint of its own colour (the PR number badge). Text on its own wash caps well below
  /// `statusGrounds`' 3:1, so this walks further, toward black or white as the status tokens do.
  public func readableOnOwnWash(_ color: NSColor, washes: [CGFloat]) -> NSColor {
    let panel = nsPanel.usingColorSpace(.sRGB) ?? nsPanel
    let tint = color.usingColorSpace(.sRGB) ?? color
    let target: NSColor = Self.luminance(of: nsFg) > Self.luminance(of: nsBg) ? .white : .black
    let grounds = washes.map { panel.blended(withFraction: $0, of: tint) ?? panel }
    return Self.legible(color, on: grounds, towards: target)
  }

  /// Whether a colour reads as a warning: orange through yellow (10°–70°) with real saturation.
  /// Orange stays in because a dozen bundled themes (Zenbones, Xcode Light, Iceberg) deliberately use
  /// it in slot 3; lime (Night Owl, 84°), red and grey are out.
  public static func isWarningHue(_ color: NSColor) -> Bool {
    guard let srgb = color.usingColorSpace(.sRGB) else { return false }
    return (10...70).contains(srgb.hueComponent * 360) && srgb.saturationComponent >= 0.25
  }

  /// Black or white on a fill — whichever actually measures better against it.
  ///
  /// Chosen by measurement rather than by a brightness threshold, which is what this used to do
  /// (`luminance > 0.6 ? .black : .white`) and which fails in a whole band: a tile at 0.54 apparent
  /// brightness took white at 1.77:1 where black gives 11.8:1 — a real, illegible monogram, found on a
  /// dark-theme fixture. Comparing both ratios has no threshold to get wrong.
  public static func contrastingForeground(for color: NSColor) -> NSColor {
    contrastRatio(.black, color) >= contrastRatio(.white, color) ? .black : .white
  }

  // MARK: Syntax highlighting

  /// The colour for a tree-sitter highlight capture, or `nil` (⇒ render in the default foreground).
  /// `onAddedBackground` applies the contrast guard against the green add tint so token colours
  /// don't wash out on added lines; context lines (≈ theme background) use the base colour.
  public func syntaxColor(forCapture capture: String, onAddedBackground: Bool = false) -> Color? {
    guard let category = Self.category(for: capture), let base = syntaxByCategory[category] else {
      return nil
    }
    guard onAddedBackground else { return Color(nsColor: base) }
    return Color(nsColor: Self.legible(base, on: nsAddBackgroundOpaque, towards: nsFg))
  }

  /// Collapse any tree-sitter capture name (e.g. `function.method.builtin`, `string.special.path`)
  /// to a colour category by its leading dotted component. Unknown captures return `nil` (default
  /// foreground). This is the whole capture→colour vocabulary — grammar-specific leaf captures fold
  /// into their family.
  public static func category(for capture: String) -> SyntaxCategory? {
    let parts = capture.split(separator: ".").map(String.init)
    let head = parts.first ?? capture
    // Prose markup (Markdown's queries) names a family by its second word: `text.title` and
    // `markup.heading` are headings, `text.literal` and `markup.raw` code. Bold and italic take a
    // colour each, since the renderers set colours, not faces.
    // The most specific known word wins: `markup.link.url` is a URL, `markup.heading.1` a heading.
    if head == "text" || head == "markup" {
      return parts.dropFirst().reversed().lazy.compactMap(markupCategory).first
    }
    switch head {
    case "keyword", "conditional", "repeat", "include", "exception", "define", "storageclass",
      "modifier", "operator":
      // `operator` reads as a keyword-ish accent rather than dim punctuation.
      return head == "operator" ? .punctuation : .keyword
    case "function", "method", "constructor", "call":
      return .function
    case "type", "class", "interface", "enum", "struct":
      return .type
    case "namespace", "module", "package":
      return .namespace
    case "constant", "boolean", "const":
      return .constant
    case "number", "float", "integer":
      return .number
    case "string", "char", "character":
      return .string
    case "comment":
      return .comment
    case "variable", "parameter", "identifier":
      return .variable
    case "property", "field", "member":
      return .property
    case "tag":
      return .tag
    case "attribute", "annotation", "decorator":
      return .attribute
    case "punctuation", "delimiter", "bracket":
      return .punctuation
    case "escape", "regex", "embedded":
      return .escape
    default:
      return nil
    }
  }

  /// A `text.<kind>` or `markup.<kind>` capture's colour, by one word of its kind.
  private static func markupCategory(_ kind: String) -> SyntaxCategory? {
    switch kind {
    case "title", "heading": .keyword
    case "literal", "raw": .string
    case "uri", "url": .attribute
    case "reference", "link": .function
    case "quote": .comment
    case "list": .punctuation
    // Bold and italic take palette slots no other Markdown capture uses (red and cyan), so they
    // stand apart from headings (magenta), code (green), link text (blue) and URLs (yellow).
    case "strong", "bold": .tag
    case "emphasis", "italic": .constant
    default: nil
    }
  }

  /// Nudge `color` toward `fg` until it has at least a 3:1 WCAG contrast ratio against `bg`, so a
  /// token colour close to the add-tint hue (e.g. a green string on the green add background) stays
  /// readable. Capped iterations; returns the best achieved if the target is unreachable.
  public static func legible(
    _ color: NSColor, on bg: NSColor, towards fg: NSColor, target: CGFloat = 3.0
  )
    -> NSColor
  {
    guard let srgb = color.usingColorSpace(.sRGB), let fgSrgb = fg.usingColorSpace(.sRGB) else {
      return color
    }
    var current = srgb
    var fraction: CGFloat = 0
    while contrastRatio(current, bg) < target, fraction < 1.0 {
      fraction += 0.2
      current = srgb.blended(withFraction: fraction, of: fgSrgb) ?? srgb
    }
    return current
  }

  /// WCAG relative-luminance contrast ratio between two colours (1…21).
  public static func contrastRatio(_ a: NSColor, _ b: NSColor) -> CGFloat {
    let la = luminance(of: a)
    let lb = luminance(of: b)
    let hi = max(la, lb)
    let lo = min(la, lb)
    return (hi + 0.05) / (lo + 0.05)
  }
}
