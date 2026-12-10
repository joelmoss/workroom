import AppKit
import Defaults
import DesignSystem
import SwiftUI

/// Settings ▸ Editor (#895): the font file tabs draw in, its size, and whether they wrap long
/// lines. The font and size follow Settings ▸ Terminal's until one is chosen here.
///
/// Each control writes its `Defaults` key, which every open file tab reads (`PlainFileViewer`), so
/// a change shows at once. A tab zoomed with ⌘+ or ⌘- keeps its zoom on top of the size here.
struct EditorSettingsPane: View {
  @Default(.editorFontFamily) private var family
  @Default(.editorFontSize) private var size
  @Default(.editorSoftWrap) private var softWrap
  // The terminal's font, which the editor's follows until one is chosen.
  @Default(.terminalFontFamily) private var terminalFamily
  @Default(.terminalFontWeight) private var terminalWeight
  @Default(.terminalFontSize) private var terminalSize

  /// The monospaced families on this Mac, found off the main thread when the pane opens.
  @State private var families: [String] = []
  /// What the Size field holds while it is being typed in; it commits on Return or when the field
  /// loses focus, as Settings ▸ Terminal's does.
  @State private var sizeDraft: Double = 13
  @FocusState private var sizeFieldFocused: Bool

  private var terminal: TerminalTypography {
    var terminal = TerminalTypography.current
    terminal.family = terminalFamily
    terminal.weight = terminalWeight
    terminal.size = terminalSize
    return terminal
  }

  private var typography: EditorTypography {
    EditorTypography(family: family, size: size, softWrap: softWrap)
  }

  /// The size the text is drawn at: the one chosen here, or the terminal's.
  private var effectiveSize: Double { typography.baseSize(terminal: terminal) }

  private var followsTerminalSize: Binding<Bool> {
    Binding(
      get: { size == nil },
      set: { follows in
        size =
          follows
          ? nil
          : TerminalTypography.clamp(
            terminalSize, to: TerminalTypography.sizeRange)
      })
  }

  var body: some View {
    Form {
      Section {
        Picker("Font", selection: $family) {
          Text("Same as Terminal (\(terminal.effectiveFamily))").tag("")
          Divider()
          if !family.isEmpty, !families.contains(family) {
            // Until the list loads, the saved font still has a row to show.
            Text(families.isEmpty ? family : "\(family) (Not Installed)").tag(family)
          }
          ForEach(families, id: \.self) { Text($0).tag($0) }
        }
        .help("The font file tabs show text in. Only monospaced fonts are listed.")
        .accessibilityIdentifier("settings.control.editorFontFamily")

        LabeledContent("Size") {
          HStack(spacing: Spacing.s) {
            TextField(
              "Size", value: $sizeDraft, format: .number.precision(.fractionLength(0...1))
            )
            .labelsHidden()
            .focused($sizeFieldFocused)
            .onSubmit(commitSizeDraft)
            .onChange(of: sizeFieldFocused) { _, focused in
              if !focused { commitSizeDraft() }
            }
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 44)
            .disabled(size == nil)
            .help(
              size == nil
                ? "File tabs use the terminal's size. Turn off Same as Terminal to choose one."
                : "The font size in points, "
                  + "\(TerminalTypography.format(TerminalTypography.sizeRange.lowerBound))–"
                  + "\(TerminalTypography.format(TerminalTypography.sizeRange.upperBound))."
            )
            .accessibilityIdentifier("settings.control.editorFontSize")
            Text("pt").foregroundStyle(.secondary)
            Stepper(
              "Size",
              value: Binding(get: { effectiveSize }, set: { size = $0 }),
              in: TerminalTypography.sizeRange, step: 1
            )
            .labelsHidden()
            .disabled(size == nil)
            .help("Make file tabs' text larger or smaller.")
          }
        }
        .onChange(of: effectiveSize) { _, size in sizeDraft = size }

        Toggle("Same size as Terminal", isOn: followsTerminalSize)
          .help("Show file tabs' text at the terminal's font size, and follow it when it changes.")
          .accessibilityIdentifier("settings.control.editorFontSizeFollowsTerminal")

        EditorTypographyPreview(font: typography.font(zoom: 0, terminal: terminal))
          .listRowInsets(
            EdgeInsets(top: Spacing.m, leading: Spacing.m, bottom: Spacing.m, trailing: Spacing.m)
          )
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Editor preview")
          .accessibilityIdentifier("settings.editor.preview")

        Text("⌘+ and ⌘- make one file tab's text larger or smaller. ⌘0 returns it to this size.")
          .font(.caption)
          .foregroundStyle(.secondary)

        HStack {
          Spacer()
          Button("Restore Defaults") { Defaults.reset(EditorTypography.keys) }
            .disabled(typography == .defaults)
            .help("Put the editor's font, size and wrapping back to Workroom's defaults.")
            .accessibilityIdentifier("settings.control.editorRestoreDefaults")
        }
      } header: {
        Text("Font")
      }

      Section {
        VStack(alignment: .leading, spacing: Spacing.xs) {
          Toggle("Wrap long lines", isOn: $softWrap)
            .help("Wrap lines longer than the tab is wide, rather than scroll sideways to them.")
            .accessibilityIdentifier("settings.control.editorSoftWrap")
          Text("View ▸ Soft Wrap turns wrapping on or off for one file tab.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } header: {
        Text("Wrapping")
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .task { await loadFamilies() }
    .onAppear { sizeDraft = effectiveSize }
  }

  /// The typed size, clamped to the range, rounded to a tenth of a point (what the field shows).
  private func commitSizeDraft() {
    guard size != nil else {
      sizeDraft = effectiveSize
      return
    }
    let clamped = TerminalTypography.clamp(sizeDraft, to: TerminalTypography.sizeRange)
    let committed = (clamped * 10).rounded() / 10
    sizeDraft = committed
    if committed != size { size = committed }
  }

  private func loadFamilies() async {
    families = await Task.detached(priority: .userInitiated) {
      TerminalFontCatalog.monospacedFamilies()
    }.value
  }
}

/// A few lines of Swift in the editor's font and the active theme's syntax colours, as a file tab
/// shows them.
struct EditorTypographyPreview: View {
  let font: NSFont
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    // `generation` is observed: reading it repaints the preview on a theme change.
    let _ = ThemeService.shared.generation
    let tokens = ThemeService.shared.tokens
    func colour(_ capture: String) -> Color {
      ThemeTokens.category(for: capture).flatMap { tokens.syntaxByCategory[$0] }
        .map { Color(nsColor: $0) } ?? Color(nsColor: tokens.nsFg)
    }
    let plain = Color(nsColor: tokens.nsFg)
    let lines: [Text] = [
      Text("// Greets each name in turn").foregroundColor(colour("comment")),
      Text("func ").foregroundColor(colour("keyword"))
        + Text("greet").foregroundColor(colour("function"))
        + Text("(_ names: [").foregroundColor(plain)
        + Text("String").foregroundColor(colour("type"))
        + Text("]) {").foregroundColor(plain),
      Text("  for ").foregroundColor(colour("keyword"))
        + Text("name ").foregroundColor(plain)
        + Text("in ").foregroundColor(colour("keyword"))
        + Text("names.prefix(").foregroundColor(plain)
        + Text("3").foregroundColor(colour("number"))
        + Text(") {").foregroundColor(plain),
      Text("    print(").foregroundColor(plain)
        + Text("\"Hello, \\(name)\"").foregroundColor(colour("string"))
        + Text(")").foregroundColor(plain),
      Text("  }").foregroundColor(plain),
      Text("}").foregroundColor(plain),
    ]
    return VStack(alignment: .leading, spacing: 2) {
      ForEach(lines.indices, id: \.self) { lines[$0] }
    }
    .font(Font(font))
    .lineLimit(1)
    .fixedSize()
    .padding(.horizontal, Spacing.l)
    .padding(.vertical, Spacing.m)
    .frame(maxWidth: .infinity, maxHeight: 220, alignment: .topLeading)
    .clipped()
    .background(Color(nsColor: tokens.nsBg), in: RoundedRectangle(cornerRadius: Radius.m))
    .overlay(
      RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
    )
    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: font.pointSize)
  }
}
