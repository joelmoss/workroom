import AppKit
import Defaults
import DesignSystem
import EditorRules
import SwiftUI
import TextEngine

/// Settings ▸ Editor (#895): the font file tabs draw in, its size and line height, the caret's
/// shape and blinking, and whether they wrap long lines. They are the editor's own: Settings ▸
/// Terminal changes none of them. Its Indentation and On Save groups (#900) give way to a
/// workroom's `.editorconfig` (ADR 0091).
///
/// Each control writes its `Defaults` key, which every open file tab reads (`PlainFileViewer`), so
/// a change shows at once. A tab zoomed with ⌘+ or ⌘- keeps its zoom on top of the size here.
struct EditorSettingsPane: View {
  @Default(.editorFontFamily) private var family
  @Default(.editorFontSize) private var size
  @Default(.editorLineHeight) private var lineHeight
  @Default(.editorCaretShape) private var caretShape
  @Default(.editorCaretBlinks) private var caretBlinks
  @Default(.editorSoftWrap) private var softWrap
  @Default(.markdownOpensPreview) private var markdownOpensPreview
  @Default(.editorIndentStyle) private var indentStyle
  @Default(.editorIndentWidth) private var indentWidth
  @Default(.editorTabWidth) private var tabWidth
  @Default(.editorTrimTrailingWhitespace) private var trimTrailingWhitespace
  @Default(.editorInsertFinalNewline) private var insertFinalNewline

  /// The monospaced families on this Mac, found off the main thread when the pane opens.
  @State private var families: [String] = []
  /// What the Size field holds while it is being typed in; it commits on Return or when the field
  /// loses focus, as Settings ▸ Terminal's does.
  @State private var sizeDraft: Double = 13
  @FocusState private var sizeFieldFocused: Bool

  private var typography: EditorTypography {
    EditorTypography(
      family: family, size: size, lineHeight: lineHeight, caretShape: caretShape,
      caretBlinks: caretBlinks, softWrap: softWrap)
  }

  /// The family shown: a family saved as "" is the bundled one.
  private var shownFamily: Binding<String> {
    Binding(get: { typography.effectiveFamily }, set: { family = $0 })
  }

  var body: some View {
    Form {
      Section {
        Picker("Font", selection: shownFamily) {
          // As Settings ▸ Terminal lists it: the font Workroom bundles, first.
          let builtIn = TerminalFontCatalog.builtInFamily
          Text("\(builtIn) (Built-in)").tag(builtIn)
          Divider()
          let shown = typography.effectiveFamily
          if shown != builtIn, !families.contains(shown) {
            // Until the list loads, the saved font still has a row to show.
            Text(families.isEmpty ? shown : "\(shown) (Not Installed)").tag(shown)
          }
          ForEach(families.filter { $0 != builtIn }, id: \.self) { Text($0).tag($0) }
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
            .help(
              "The font size in points, "
                + "\(TerminalTypography.format(TerminalTypography.sizeRange.lowerBound))–"
                + "\(TerminalTypography.format(TerminalTypography.sizeRange.upperBound))."
            )
            .accessibilityIdentifier("settings.control.editorFontSize")
            Text("pt").foregroundStyle(.secondary)
            Stepper(
              "Size",
              value: Binding(get: { typography.baseSize }, set: { size = $0 }),
              in: TerminalTypography.sizeRange, step: 1
            )
            .labelsHidden()
            .help("Make file tabs' text larger or smaller.")
          }
        }
        .onChange(of: size) { _, size in sizeDraft = size }

        LabeledContent("Line height") {
          HStack(spacing: Spacing.m) {
            Slider(value: $lineHeight, in: TerminalTypography.lineHeightRange, step: 0.05)
              .frame(minWidth: 140)
              .help("The space each line of a file tab takes, as a multiple of the font's own.")
              .accessibilityValue(Text(lineHeight, format: .number.precision(.fractionLength(2))))
              .accessibilityIdentifier("settings.control.editorLineHeight")
            Text(lineHeight, format: .number.precision(.fractionLength(2)))
              .monospacedDigit()
              .foregroundStyle(.secondary)
              .frame(width: 34, alignment: .trailing)
              .accessibilityHidden(true)
          }
        }

        EditorTypographyPreview(typography: typography)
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
            .help(
              "Put the editor's font, size, line height, cursor and wrapping back to Workroom's "
                + "defaults."
            )
            .accessibilityIdentifier("settings.control.editorRestoreDefaults")
        }
      } header: {
        Text("Font")
      }

      Section {
        Picker("Shape", selection: $caretShape) {
          ForEach(EditorCaretShape.allCases) { Text($0.label).tag($0) }
        }
        .help("The shape of the cursor that shows where you are in a file tab.")
        .accessibilityIdentifier("settings.control.editorCaretShape")

        Toggle("Blink", isOn: $caretBlinks)
          .help("Make the cursor blink.")
          .accessibilityIdentifier("settings.control.editorCaretBlinks")
      } header: {
        Text("Cursor")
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

      Section {
        Picker("Indent using", selection: $indentStyle) {
          ForEach(EditorIndentStyleSetting.allCases) { Text($0.label).tag($0) }
        }
        .help("Whether Tab indents with tabs or spaces. Detect follows the file's own lines.")
        .accessibilityIdentifier("settings.control.editorIndentStyle")

        LabeledContent("Indent width") {
          HStack(spacing: Spacing.s) {
            Text(indentWidth == 0 ? "Detect" : "\(indentWidth)")
              .monospacedDigit()
              .foregroundStyle(.secondary)
            Stepper(
              "Indent width", value: $indentWidth, in: 0...EditorSettings.widthRange.upperBound
            )
            .labelsHidden()
            .accessibilityValue(Text(indentWidth == 0 ? "Detect" : "\(indentWidth) columns"))
          }
        }
        .help(
          "How many columns one indent level is. Detect follows the file's own lines; step below 1 "
            + "to get back to it."
        )
        .accessibilityIdentifier("settings.control.editorIndentWidth")

        LabeledContent("Tab width") {
          HStack(spacing: Spacing.s) {
            Text("\(tabWidth)")
              .monospacedDigit()
              .foregroundStyle(.secondary)
            Stepper("Tab width", value: $tabWidth, in: EditorSettings.widthRange)
              .labelsHidden()
              .accessibilityValue(Text("\(tabWidth) columns"))
          }
        }
        .help("How many columns wide a tab character is drawn, in file tabs and diffs.")
        .accessibilityIdentifier("settings.control.editorTabWidth")
      } header: {
        Text("Indentation")
      }

      Section {
        Toggle("Trim trailing whitespace", isOn: $trimTrailingWhitespace)
          .help("Take the spaces and tabs off the end of every line when a file is saved.")
          .accessibilityIdentifier("settings.control.editorTrimTrailingWhitespace")
        Toggle("Insert final newline", isOn: $insertFinalNewline)
          .help("End a saved file with a line break, when it doesn't end with one.")
          .accessibilityIdentifier("settings.control.editorInsertFinalNewline")
      } header: {
        Text("On Save")
      } footer: {
        Text("A workroom's `.editorconfig` overrides these.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Section {
        VStack(alignment: .leading, spacing: Spacing.xs) {
          Picker("Open Markdown files as", selection: $markdownOpensPreview) {
            Text("Preview").tag(true)
            Text("Source").tag(false)
          }
          .help("Whether a Markdown file opens rendered, or as its source text.")
          .accessibilityIdentifier("settings.control.markdownOpensPreview")
          Text("The Source and Preview switch in a Markdown file's tab changes it for that tab.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } header: {
        Text("Markdown")
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .task { await loadFamilies() }
    .onAppear { sizeDraft = typography.baseSize }
  }

  /// The typed size, clamped to the range, rounded to a tenth of a point (what the field shows).
  private func commitSizeDraft() {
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

/// A few lines of Swift in the editor's font, line height and the active theme's syntax colours,
/// with the editor's cursor, blinking if it blinks: what a file tab will look like.
struct EditorTypographyPreview: View {
  let typography: EditorTypography
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    // `generation` is observed: reading it repaints the preview on a theme change.
    let _ = ThemeService.shared.generation
    let tokens = ThemeService.shared.tokens
    let font = typography.font(zoom: 0)
    let metrics = CaretMetrics(font: font, lineHeight: typography.effectiveLineHeight)
    func colour(_ capture: String) -> Color {
      ThemeTokens.category(for: capture).flatMap { tokens.syntaxByCategory[$0] }
        .map { Color(nsColor: $0) } ?? Color(nsColor: tokens.nsFg)
    }
    let plain = Color(nsColor: tokens.nsFg)
    // Verbatim: a string literal is read as Markdown, which drops the backslash of `\(name)`.
    func code(_ text: String, _ colour: Color) -> Text {
      Text(verbatim: text).foregroundColor(colour)
    }
    return VStack(alignment: .leading, spacing: 0) {
      row(metrics) { code("// Greets each name in turn", colour("comment")) }
      HStack(spacing: 0) {
        row(metrics) { code("func ", colour("keyword")) }
        // The cursor on the function's name, as a file tab draws it.
        ZStack(alignment: .leading) {
          row(metrics) { code("greet", colour("function")) }
          EditorPreviewCaret(
            shape: typography.caretShape, blinks: typography.caretBlinks, metrics: metrics,
            colour: plain, covered: code("g", Color(nsColor: tokens.nsBg)))
        }
        row(metrics) {
          code("(_ names: [", plain) + code("String", colour("type")) + code("]) {", plain)
        }
      }
      row(metrics) {
        code("  for ", colour("keyword")) + code("name ", plain) + code("in ", colour("keyword"))
          + code("names.prefix(", plain) + code("3", colour("number")) + code(") {", plain)
      }
      row(metrics) {
        code("    print(", plain) + code("\"Hello, \\(name)\"", colour("string")) + code(")", plain)
      }
      row(metrics) { code("  }", plain) }
      row(metrics) { code("}", plain) }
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
    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: typography)
  }

  /// One line: the text centred in a row of the line height, as the text engine centres it.
  private func row(_ metrics: CaretMetrics, @ViewBuilder _ content: () -> Text)
    -> some View
  {
    content().frame(height: metrics.rowHeight, alignment: .center)
  }
}

/// The preview's cursor, drawn as the text engine draws a file tab's, to its measures
/// (`CaretMetrics`), and blinking at its pace when it blinks.
private struct EditorPreviewCaret: View {
  let shape: EditorCaretShape
  let blinks: Bool
  let metrics: CaretMetrics
  let colour: Color
  /// The character a block covers, in the background's colour.
  let covered: Text

  var body: some View {
    if blinks {
      TimelineView(.periodic(from: .now, by: CaretMetrics.blinkInterval)) { context in
        let phase = Int(context.date.timeIntervalSinceReferenceDate / CaretMetrics.blinkInterval)
        caret.opacity(phase.isMultiple(of: 2) ? 1 : 0)
      }
    } else {
      caret
    }
  }

  /// As tall as the text, centred in its row, but clipped to a row shorter than the text (a line
  /// height under 1), as a file tab's is: it never covers the lines above and below.
  @ViewBuilder private var caret: some View {
    ZStack(alignment: .topLeading) {
      switch shape {
      case .bar:
        Rectangle().fill(colour)
          .frame(width: CaretMetrics.lineWidth, height: metrics.caretHeight)
      case .block:
        // The character where the row draws it: centred in the text's height, then clipped.
        covered.frame(width: metrics.characterWidth, height: metrics.textHeight)
          .frame(height: metrics.caretHeight)
          .background(colour)
          .clipped()
      case .underline:
        Rectangle().fill(colour)
          .frame(width: metrics.characterWidth, height: CaretMetrics.underlineThickness)
          .frame(height: metrics.caretHeight, alignment: .bottom)
      case .hollowBlock:
        Rectangle().strokeBorder(colour, lineWidth: CaretMetrics.lineWidth)
          .frame(width: metrics.characterWidth, height: metrics.caretHeight)
      }
    }
    .frame(height: metrics.rowHeight, alignment: .leading)
  }
}
