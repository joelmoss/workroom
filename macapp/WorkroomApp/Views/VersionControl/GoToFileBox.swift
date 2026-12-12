import AppKit
import DesignSystem
import SwiftUI

/// Go to File's box (#903): a search field and the files that match, attached to the top centre
/// of the window it opened in (`GoToFilePresenter`). Typing always goes to the field. ↑ and ↓, or
/// ⌃P and ⌃N, move the selection; Return opens it; Esc closes the box.
struct GoToFileBox: View {
  @ObservedObject var model: GoToFileModel
  let onOpen: (String) -> Void
  /// Go to Line's Return (#900).
  var onGoToLine: () -> Void = {}
  let onClose: () -> Void
  /// The box's frame in its window, top-left origin: what a click outside it is told by.
  let onFrame: (CGRect) -> Void

  @Environment(\.themeTokens) private var tokens

  /// About twelve rows show before the list scrolls.
  static let rowHeight: CGFloat = 28
  static let visibleRows = 12

  var body: some View {
    VStack(spacing: 0) {
      field
      if hasBody {
        Divider().overlay(tokens.border)
        content
      }
    }
    .frame(maxWidth: .infinity)
    .background(tokens.panel)
    .clipShape(RoundedRectangle(cornerRadius: Radius.m, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: Radius.m, style: .continuous)
        .strokeBorder(tokens.border, lineWidth: 1)
    )
    .onGeometryChange(for: CGRect.self) {
      $0.frame(in: .global)
    } action: {
      onFrame($0)
    }
    .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
    .padding(.horizontal, Spacing.xxl)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("goToFile.box")
    .onChange(of: model.phase) { _, phase in announce(phase) }
    .task(id: model.query) {
      // The count, once typing pauses, so VoiceOver doesn't read one per keystroke.
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled else { return }
      if model.isGoToLine {
        if model.lineReveal != nil { GoToFileAnnouncer.announce(lineNote) }
        return
      }
      guard model.phase == .ready, !model.showsRecents else { return }
      GoToFileAnnouncer.announce(model.countAnnouncement)
    }
  }

  private var field: some View {
    HStack(spacing: Spacing.m) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(tokens.fgMuted)
        .accessibilityHidden(true)
      GoToFileField(
        text: $model.query,
        onMove: { model.move($0) },
        onReturn: openSelected,
        onCancel: onClose
      )
      .frame(maxWidth: .infinity)
      if !model.isGoToLine && (model.phase == .listing || model.phase == .resolving) {
        ProgressView().controlSize(.small)
          .accessibilityLabel("Listing files")
      }
    }
    .padding(.horizontal, Spacing.l)
    .frame(height: 40)
  }

  /// Whether anything shows under the field.
  private var hasBody: Bool {
    if model.isGoToLine { return true }
    return switch model.phase {
    case .resolving: false
    case .ready: !model.rows.isEmpty || !model.query.isEmpty || model.showsEarlierListing
    default: true
    }
  }

  @ViewBuilder private var content: some View {
    if model.isGoToLine {
      note(lineNote)
    } else {
      fileContent
    }
  }

  /// Go to Line's line under the field (#900): where Return goes, or what to type.
  private var lineNote: String {
    guard let reveal = model.lineReveal else { return "Type a line number, or line:column" }
    if let column = reveal.column {
      return "Go to line \(reveal.line.formatted()), column \(column.formatted())"
    }
    return "Go to line \(reveal.line.formatted())"
  }

  @ViewBuilder private var fileContent: some View {
    switch model.phase {
    case .resolving:
      EmptyView()
    case .notARepository:
      note("Not a git repository")
    case .listing:
      note("Listing files…")
    case .failed(let message, let retryable):
      HStack(spacing: Spacing.m) {
        Image(systemName: "exclamationmark.triangle")
          .foregroundStyle(tokens.fgMuted)
          .accessibilityHidden(true)
        Text(message)
          .font(.callout)
          .foregroundStyle(tokens.fgMuted)
          .lineLimit(2)
        Spacer(minLength: 0)
        if retryable {
          Button("Try Again", action: model.retry)
            .controlSize(.small)
            .help("List this repository's files again.")
        }
      }
      .padding(.horizontal, Spacing.l)
      .padding(.vertical, Spacing.m)
    case .ready:
      VStack(spacing: 0) {
        if model.showsEarlierListing {
          note("Showing the last listing; the host isn't answering")
          Divider().overlay(tokens.border)
        }
        if model.rows.isEmpty {
          if !model.query.isEmpty {
            note(
              model.reveal != nil && GoToFileModel.isBareLine(model.query)
                ? "Type part of a file's path before the line number" : "No matching files")
          }
        } else {
          results
        }
      }
    }
  }

  private var results: some View {
    VStack(spacing: 0) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
              GoToFileRowView(row: row, selected: index == model.selection)
                .frame(height: Self.rowHeight)
                .id(row.id)
                .contentShape(Rectangle())
                .onTapGesture {
                  model.selection = index
                  openSelected()
                }
            }
          }
          .padding(.vertical, Spacing.xs)
        }
        .frame(height: listHeight)
        .onChange(of: model.selection) { _, selection in
          guard model.rows.indices.contains(selection) else { return }
          proxy.scrollTo(model.rows[selection].id)
        }
      }
      if model.more > 0 {
        Divider().overlay(tokens.border)
        Text("\(model.more.formatted()) more, keep typing")
          .font(.footnote)
          .foregroundStyle(tokens.fgDim)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, Spacing.l)
          .padding(.vertical, Spacing.s)
          .accessibilityIdentifier("goToFile.more")
      }
    }
  }

  private var listHeight: CGFloat {
    CGFloat(min(model.rows.count, Self.visibleRows)) * Self.rowHeight + 2 * Spacing.xs
  }

  private func note(_ text: String) -> some View {
    Text(text)
      .font(.callout)
      .foregroundStyle(tokens.fgMuted)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, Spacing.l)
      .padding(.vertical, Spacing.m)
      .accessibilityIdentifier("goToFile.note")
  }

  private func openSelected() {
    if model.isGoToLine {
      if model.lineReveal != nil { onGoToLine() } else { NSSound.beep() }
      return
    }
    guard let path = model.selectedPath else { return }
    onOpen(path)
  }

  private func announce(_ phase: GoToFileModel.Phase) {
    guard !model.isGoToLine else { return }
    switch phase {
    case .listing: GoToFileAnnouncer.announce("Listing files…")
    case .notARepository: GoToFileAnnouncer.announce("Not a git repository")
    case .failed(let message, _): GoToFileAnnouncer.announce(message)
    case .resolving, .ready: break
    }
  }
}

/// One result: the file's name in full and bold, then its folder, dimmed and shortened in the
/// middle when space runs out, with the matched characters picked out.
struct GoToFileRowView: View {
  let row: GoToFileRow
  let selected: Bool

  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: Spacing.s) {
      Image(systemName: "doc.text")
        .foregroundStyle(tokens.fgMuted)
        .font(.callout)
        .accessibilityHidden(true)
      Text(highlighted(row.name, row.nameMatches, base: tokens.fg))
        .font(.callout.weight(.semibold))
        .lineLimit(1)
        .fixedSize()
      Text(highlighted(row.folder, row.folderMatches, base: tokens.fgDim))
        .font(.callout)
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, Spacing.l)
    .frame(maxHeight: .infinity)
    .background(
      RowHighlight(selected: selected, hovered: false, horizontalPadding: Spacing.xs)
    )
    .help(row.path)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(row.folder.isEmpty ? row.name : "\(row.name), \(row.folder)")
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier("goToFile.row")
  }

  /// `text` with the characters at `offsets` (into its Unicode scalars) in the accent colour.
  private func highlighted(_ text: String, _ offsets: [Int], base: Color) -> AttributedString {
    var result = AttributedString()
    let marked = Set(offsets)
    var run = ""
    var runMarked = false
    func flush() {
      guard !run.isEmpty else { return }
      var part = AttributedString(run)
      part.foregroundColor = runMarked ? tokens.accent : base
      result += part
      run = ""
    }
    for (offset, scalar) in text.unicodeScalars.enumerated() {
      let isMarked = marked.contains(offset)
      if isMarked != runMarked {
        flush()
        runMarked = isMarked
      }
      run.unicodeScalars.append(scalar)
    }
    flush()
    return result
  }
}

/// Go to File's search field: an AppKit field, so the standard key bindings arrive as commands.
/// ↑ and ⌃P are both `moveUp:`, ↓ and ⌃N both `moveDown:`, Return `insertNewline:` and Esc
/// `cancelOperation:`.
struct GoToFileField: NSViewRepresentable {
  @Binding var text: String
  let onMove: (Int) -> Void
  let onReturn: () -> Void
  let onCancel: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> FocusingTextField {
    let field = FocusingTextField()
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.font = .systemFont(ofSize: NSFont.systemFontSize + 3)
    field.placeholderString = "Go to File"
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.lineBreakMode = .byClipping
    field.delegate = context.coordinator
    field.setAccessibilityLabel("Go to File")
    field.setAccessibilityIdentifier("goToFile.field")
    return field
  }

  func updateNSView(_ field: FocusingTextField, context: Context) {
    context.coordinator.parent = self
    if field.stringValue != text { field.stringValue = text }
  }

  final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: GoToFileField

    init(_ parent: GoToFileField) { self.parent = parent }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      parent.text = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector)
      -> Bool
    {
      switch selector {
      case #selector(NSResponder.moveUp(_:)):
        parent.onMove(-1)
      case #selector(NSResponder.moveDown(_:)):
        parent.onMove(1)
      case #selector(NSResponder.insertNewline(_:)):
        parent.onReturn()
      case #selector(NSResponder.cancelOperation(_:)):
        parent.onCancel()
      default:
        return false
      }
      return true
    }
  }
}

/// A text field that takes the keyboard as soon as it is in a window.
final class FocusingTextField: NSTextField {
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard let window else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window === window else { return }
      window.makeFirstResponder(self)
      // The caret after what the field starts with (Go to Line's `:`), not all of it selected,
      // so the line number is typed after it.
      let end = (self.stringValue as NSString).length
      self.currentEditor()?.selectedRange = NSRange(location: end, length: 0)
    }
  }
}

/// What Go to File tells VoiceOver: the match count, "Listing files…" and errors.
enum GoToFileAnnouncer {
  @MainActor static func announce(_ text: String) {
    guard let element = NSApp.keyWindow ?? NSApp.mainWindow else { return }
    NSAccessibility.post(
      element: element, notification: .announcementRequested,
      userInfo: [
        .announcement: text,
        .priority: NSAccessibilityPriorityLevel.high.rawValue,
      ])
  }
}
