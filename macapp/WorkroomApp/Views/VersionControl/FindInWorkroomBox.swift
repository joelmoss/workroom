import AppKit
import DesignSystem
import SwiftUI
import WorkroomVCS

/// Find in Workroom's box (#904): a query with its Match Case, Whole Word and Regular Expression
/// toggles, a Files field and Include ignored files, then the results grouped by file, with the
/// lines around the selected match under them. Attached to the top centre of the window it opened
/// in (`FindInWorkroomPresenter`), as Go to File's box is. Typing goes to the query field; ↑ and ↓,
/// or ⌃P and ⌃N, move between matches; Return opens one; Tab moves between the two fields; Esc
/// closes the box.
struct FindInWorkroomBox: View {
  @ObservedObject var model: FindInWorkroomModel
  /// The height the box may take in its window: the list shrinks, and the preview hides, to fit.
  let availableHeight: CGFloat
  /// Opens a row: a match, or a file's first match.
  let onOpen: (Int) -> Void
  let onClose: () -> Void
  /// The box's frame in its window, top-left origin: what a click outside it is told by.
  let onFrame: (CGRect) -> Void

  @Environment(\.themeTokens) private var tokens
  @State private var focus = FindFieldFocus()
  /// The spinner shows only once a search has run 200 ms, so quick searches never flash it.
  @State private var showsSpinner = false
  /// "Searching…" shows only once a search with no rows yet has run 300 ms.
  @State private var showsSearchingNote = false
  @State private var selectionAnnouncement: Task<Void, Never>?

  static let rowHeight: CGFloat = 24
  static let visibleRows = 16
  static let queryRowHeight: CGFloat = 40
  static let optionsRowHeight: CGFloat = 30
  static let previewLineHeight: CGFloat = 18
  static let previewHeaderHeight: CGFloat = 26
  /// Lines in the preview: the match's and four either side.
  static let previewLines = 9
  /// The preview shows only when the window leaves the box at least this much height.
  static let previewMinimumHeight: CGFloat = 520
  static let lineNumberWidth: CGFloat = 44

  var body: some View {
    VStack(spacing: 0) {
      queryRow
      optionsRow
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
    .accessibilityIdentifier("findInWorkroom.box")
    .onChange(of: model.phase) { _, _ in announcePhase() }
    .onChange(of: model.selectedID) { _, _ in announceSelection() }
    .task(id: isSearching) {
      guard isSearching else {
        showsSpinner = false
        showsSearchingNote = false
        return
      }
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled else { return }
      showsSpinner = true
      try? await Task.sleep(for: .milliseconds(100))
      guard !Task.isCancelled else { return }
      showsSearchingNote = true
    }
    .task(id: model.query + "\u{0}" + model.globsText) {
      // The summary, once typing pauses, so VoiceOver doesn't read one per keystroke.
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled, case .finished = model.phase else { return }
      GoToFileAnnouncer.announce(model.summary)
    }
    .onDisappear { selectionAnnouncement?.cancel() }
  }

  // MARK: - Query and options

  private var queryRow: some View {
    HStack(spacing: Spacing.m) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(tokens.fgMuted)
        .accessibilityHidden(true)
      GoToFileField(
        text: $model.query,
        onMove: { model.move($0) },
        onReturn: openSelected,
        onCancel: onClose,
        placeholder: "Find in Workroom",
        accessibilityLabel: "Find in Workroom",
        identifier: "findInWorkroom.field",
        selectsAllOnFocus: true,
        onTab: focusGlobs,
        onMake: { [focus] in focus.query = $0 }
      )
      .frame(maxWidth: .infinity)
      if isSearching && showsSpinner {
        ProgressView().controlSize(.small)
          .accessibilityLabel("Searching")
      }
      HStack(spacing: Spacing.xxs) {
        optionToggle(
          isOn: $model.caseSensitive, help: "Match Case (⌥⌘C)", label: "Match Case",
          identifier: "findInWorkroom.caseSensitive"
        ) {
          Text("Aa").font(.callout.weight(.medium))
        }
        optionToggle(
          isOn: $model.wholeWord, help: "Whole Word (⌥⌘W)", label: "Whole Word",
          identifier: "findInWorkroom.wholeWord"
        ) {
          Text("ab").font(.callout.weight(.medium)).underline()
        }
        optionToggle(
          isOn: $model.regex, help: "Regular Expression (⌥⌘R)", label: "Regular Expression",
          identifier: "findInWorkroom.regex"
        ) {
          Text(".*").font(.system(.callout, design: .monospaced).weight(.semibold))
        }
      }
      .fixedSize()
    }
    .padding(.horizontal, Spacing.l)
    .frame(height: Self.queryRowHeight)
  }

  private func optionToggle(
    isOn: Binding<Bool>, help: String, label: String, identifier: String,
    @ViewBuilder glyph: () -> some View
  ) -> some View {
    Button {
      isOn.wrappedValue.toggle()
    } label: {
      glyph()
        .foregroundStyle(isOn.wrappedValue ? tokens.accent : tokens.fgMuted)
        .frame(width: 24, height: 22)
        .background(
          RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
            .fill(isOn.wrappedValue ? tokens.accentSoft : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(label)
    .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    .accessibilityIdentifier(identifier)
  }

  private var optionsRow: some View {
    HStack(spacing: Spacing.m) {
      Text("Files")
        .foregroundStyle(tokens.fgMuted)
        .accessibilityHidden(true)
        .fixedSize()
      GoToFileField(
        text: $model.globsText,
        onMove: { model.move($0) },
        onReturn: openSelected,
        onCancel: onClose,
        placeholder: "e.g. app/**/*.rb, !vendor",
        accessibilityLabel: "Files to search",
        identifier: "findInWorkroom.globs",
        fontSize: NSFont.systemFontSize,
        autoFocus: false,
        onTab: focusQuery,
        onMake: { [focus] in focus.globs = $0 }
      )
      .padding(.horizontal, Spacing.s)
      .frame(height: 22)
      .background(
        RoundedRectangle(cornerRadius: Radius.s, style: .continuous).fill(tokens.surface)
      )
      // Shrinks before the checkbox and the summary do in a narrow window.
      .frame(minWidth: 90, idealWidth: 260, maxWidth: 260)
      Toggle("Include ignored files", isOn: $model.includeIgnored)
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .fixedSize()
        .accessibilityIdentifier("findInWorkroom.includeIgnored")
      Spacer(minLength: 0)
      if showsSummary {
        // A long summary (the 5,000-result cap) gives way to the fields, ending in "…", with the
        // whole of it in the tooltip and to VoiceOver.
        Text(model.summary)
          .font(.footnote)
          .monospacedDigit()
          .foregroundStyle(tokens.fgDim)
          .lineLimit(1)
          .truncationMode(.tail)
          .layoutPriority(-1)
          .help(model.summary)
          .accessibilityIdentifier("findInWorkroom.summary")
      }
    }
    .font(.callout)
    .padding(.horizontal, Spacing.l)
    .frame(height: Self.optionsRowHeight)
    .padding(.bottom, Spacing.xxs)
  }

  private var showsSummary: Bool {
    guard !model.query.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
    return switch model.phase {
    case .finished: true
    case .searching: !model.visibleRows.isEmpty
    default: false
    }
  }

  // MARK: - Body

  private var isSearching: Bool {
    if case .searching = model.phase { return true }
    return false
  }

  /// Whether anything shows under the options.
  private var hasBody: Bool {
    switch model.phase {
    case .resolving: false
    case .searching: !model.visibleRows.isEmpty || showsSearchingNote
    default: true
    }
  }

  @ViewBuilder private var content: some View {
    switch model.phase {
    case .resolving:
      EmptyView()
    case .notARepository:
      note("Not a git repository")
    case .idle:
      VStack(alignment: .leading, spacing: Spacing.xs) {
        Text("Type to search every file in \(model.rootName).")
        Text(
          "Tab to filter by file. ⌥⌘C, ⌥⌘W and ⌥⌘R switch Match Case, Whole Word and "
            + "Regular Expression."
        )
        .fixedSize(horizontal: false, vertical: true)
      }
      .font(.callout)
      .foregroundStyle(tokens.fgDim)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, Spacing.l)
      .padding(.vertical, Spacing.m)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("findInWorkroom.note")
    case .failed(let message, let retryable):
      HStack(spacing: Spacing.m) {
        Image(systemName: "exclamationmark.triangle")
          .foregroundStyle(tokens.fgMuted)
          .accessibilityHidden(true)
        Text(message)
          .font(.callout)
          .foregroundStyle(tokens.fgMuted)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
        Spacer(minLength: 0)
        if retryable {
          Button("Try Again") { model.retry() }
            .controlSize(.small)
            .help("Search again.")
        }
      }
      .padding(.horizontal, Spacing.l)
      .padding(.vertical, Spacing.m)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("findInWorkroom.note")
    case .searching where model.visibleRows.isEmpty:
      note("Searching…")
    case .finished where model.visibleRows.isEmpty:
      note("No results")
    case .searching, .finished:
      results
    }
  }

  private var results: some View {
    VStack(spacing: 0) {
      ScrollViewReader { proxy in
        // `List`, as `DiffViewer.unifiedBody`: it virtualizes rows and their accessibility, so
        // 5,000 results cost what the visible ones do. One identity per row (`Identifiable`);
        // a second `.id()` would stop lazy realization.
        List {
          ForEach(model.visibleRows) { row in
            rowView(row)
              .frame(height: Self.rowHeight)
              .listRowInsets(EdgeInsets())
              .listRowSeparator(.hidden)
          }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollContentBackground(.hidden)
        .frame(height: listHeight)
        .onAppear { scrollToSelection(proxy) }
        .onChange(of: model.selectedID) { _, _ in scrollToSelection(proxy) }
      }
      if let row = model.selectedRow, case .match(let match) = row.kind, showsPreview {
        Divider().overlay(tokens.border)
        FindInWorkroomPreview(
          name: (row.path as NSString).lastPathComponent, match: match,
          preview: preview(of: row, match)
        )
        .frame(height: Self.previewHeight)
      }
    }
  }

  @ViewBuilder private func rowView(_ row: FindInWorkroomRow) -> some View {
    switch row.kind {
    case .file(let matches):
      FindInWorkroomFileRowView(
        row: row, matches: matches, collapsed: model.collapsed.contains(row.path),
        onToggle: { [model] in model.toggleCollapsed(row.path) },
        onOpen: { onOpen(row.id) }
      )
      .equatable()
    case .match(let match):
      FindInWorkroomMatchRowView(
        id: row.id, match: match, selected: row.id == model.selectedID,
        onOpen: { [model] in
          model.selectedID = row.id
          onOpen(row.id)
        }
      )
      .equatable()
    }
  }

  private var showsPreview: Bool { availableHeight >= Self.previewMinimumHeight }

  /// The model's preview when it is of this match, so a previous match's lines never show.
  private func preview(of row: FindInWorkroomRow, _ match: FileSearchMatch) -> FindPreview? {
    guard let preview = model.preview, preview.path == row.path, preview.line == match.line
    else { return nil }
    return preview
  }

  static var previewHeight: CGFloat {
    previewHeaderHeight + CGFloat(previewLines) * previewLineHeight
  }

  /// Up to sixteen rows, then whatever the window leaves after the fields and the preview, and
  /// never less than one row.
  private var listHeight: CGFloat {
    let preview = model.selectedRow != nil && showsPreview ? Self.previewHeight + 1 : 0
    let room = availableHeight - Self.queryRowHeight - Self.optionsRowHeight - preview - 2
    let wanted = CGFloat(min(model.visibleRows.count, Self.visibleRows)) * Self.rowHeight
    return max(Self.rowHeight, min(wanted, room))
  }

  private func scrollToSelection(_ proxy: ScrollViewProxy) {
    guard let id = model.selectedID else { return }
    proxy.scrollTo(id, anchor: .center)
  }

  private func note(_ text: String) -> some View {
    Text(text)
      .font(.callout)
      .foregroundStyle(tokens.fgMuted)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, Spacing.l)
      .padding(.vertical, Spacing.m)
      .accessibilityIdentifier("findInWorkroom.note")
  }

  // MARK: - Actions

  private func openSelected() {
    guard let id = model.selectedID else {
      NSSound.beep()
      return
    }
    onOpen(id)
  }

  private func focusGlobs() {
    guard let field = focus.globs else { return }
    field.window?.makeFirstResponder(field)
  }

  private func focusQuery() {
    guard let field = focus.query else { return }
    field.window?.makeFirstResponder(field)
  }

  private func announcePhase() {
    switch model.phase {
    case .finished: GoToFileAnnouncer.announce(model.summary)
    case .failed(let message, _): GoToFileAnnouncer.announce(message)
    case .notARepository: GoToFileAnnouncer.announce("Not a git repository")
    case .resolving, .idle, .searching: break
    }
  }

  /// The selected row's label once ↑ and ↓ settle, since the keyboard stays in the field.
  private func announceSelection() {
    selectionAnnouncement?.cancel()
    selectionAnnouncement = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled, let row = model.selectedRow,
        case .match(let match) = row.kind
      else { return }
      GoToFileAnnouncer.announce(FindInWorkroomMatchRowView.label(match))
    }
  }
}

/// The two text fields Tab moves between, set as each is made.
final class FindFieldFocus {
  weak var query: NSTextField?
  weak var globs: NSTextField?
}

/// A file's row: a chevron that folds its matches, its name in bold, its folder dimmed and
/// shortened in the middle, and its count.
struct FindInWorkroomFileRowView: View, Equatable {
  let row: FindInWorkroomRow
  let matches: Int
  let collapsed: Bool
  let onToggle: () -> Void
  let onOpen: () -> Void

  @Environment(\.themeTokens) private var tokens
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.row == rhs.row && lhs.matches == rhs.matches && lhs.collapsed == rhs.collapsed
  }

  var body: some View {
    HStack(spacing: Spacing.s) {
      Button(action: onToggle) {
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(tokens.fgMuted)
          .rotationEffect(.degrees(collapsed ? 0 : 90))
          .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: collapsed)
          .frame(width: 16, height: Self.height)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHidden(true)
      Image(systemName: "doc.text")
        .foregroundStyle(tokens.fgMuted)
        .accessibilityHidden(true)
      Text(row.name)
        .font(.callout.weight(.semibold))
        .foregroundStyle(tokens.fg)
        .lineLimit(1)
        .truncationMode(.middle)
        .layoutPriority(1)
      Text(row.folder)
        .foregroundStyle(tokens.fgDim)
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: Spacing.s)
      Text(matches.formatted())
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(tokens.fgMuted)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, 1)
        .background(Capsule().fill(tokens.surface))
        .fixedSize()
    }
    .font(.callout)
    .padding(.leading, Spacing.s)
    .padding(.trailing, Spacing.l)
    .frame(maxHeight: .infinity)
    .contentShape(Rectangle())
    .onTapGesture(perform: onOpen)
    .help(row.path)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction(.default, onOpen)
    .accessibilityAction(named: collapsed ? "Expand" : "Collapse", onToggle)
    .accessibilityIdentifier("findInWorkroom.file")
  }

  private static let height = FindInWorkroomBox.rowHeight

  private var label: String {
    let count = matches == 1 ? "1 result" : "\(matches.formatted()) results"
    return row.folder.isEmpty ? "\(row.name), \(count)" : "\(row.name), \(row.folder), \(count)"
  }
}

/// A match's row, indented under its file: the line number, then the line around the match with
/// the match in the system's find highlight.
struct FindInWorkroomMatchRowView: View, Equatable {
  let id: Int
  let match: FileSearchMatch
  let selected: Bool
  let onOpen: () -> Void

  @Environment(\.themeTokens) private var tokens

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.selected == rhs.selected && lhs.match == rhs.match
  }

  var body: some View {
    HStack(spacing: Spacing.m) {
      Text(match.line.formatted())
        .font(.caption.monospacedDigit())
        .foregroundStyle(tokens.fgDim)
        .frame(width: FindInWorkroomBox.lineNumberWidth, alignment: .trailing)
      Text(FindHighlight.attributed(match, base: tokens.fg))
        .font(.system(.callout, design: .monospaced))
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.leading, Spacing.xl)
    .padding(.trailing, Spacing.l)
    .frame(maxHeight: .infinity)
    .background(RowHighlight(selected: selected, hovered: false, horizontalPadding: Spacing.xs))
    .contentShape(Rectangle())
    .onTapGesture(perform: onOpen)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Self.label(match))
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    .accessibilityAction(.default, onOpen)
    .accessibilityIdentifier("findInWorkroom.match")
  }

  static func label(_ match: FileSearchMatch) -> String {
    "Line \(match.line.formatted()): \(match.text.trimmingCharacters(in: .whitespaces))"
  }
}

/// The lines around the selected match: its file and line, then four lines either side, with the
/// match's line tinted and its match highlighted.
struct FindInWorkroomPreview: View {
  let name: String
  let match: FileSearchMatch
  /// The read lines, when they are this match's; nil while they load.
  let preview: FindPreview?

  @Environment(\.themeTokens) private var tokens

  var body: some View {
    VStack(spacing: 0) {
      header
      VStack(spacing: 0) {
        switch preview?.state {
        case .ready?:
          if let preview {
            ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
              if line.number == preview.matchLine {
                matchLine
              } else {
                contextLine(number: line.number, text: line.text)
              }
            }
          }
        case .unavailable?:
          matchLine
          Text("Can't show the lines around it.")
            .font(.callout)
            .foregroundStyle(tokens.fgDim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, Spacing.xl + FindInWorkroomBox.lineNumberWidth + Spacing.m)
            .frame(height: FindInWorkroomBox.previewLineHeight)
        case .loading?, nil:
          matchLine
        }
      }
      .frame(maxHeight: .infinity, alignment: .top)
      .clipped()
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Preview of \(name), line \(match.line.formatted())")
    .accessibilityIdentifier("findInWorkroom.preview")
  }

  private var header: some View {
    HStack(spacing: 0) {
      Text(name)
        .font(.callout.weight(.semibold))
        .foregroundStyle(tokens.fg)
        .lineLimit(1)
        .truncationMode(.middle)
      Text(":\(match.line)")
        .font(.callout.monospacedDigit())
        .foregroundStyle(tokens.fgMuted)
        .fixedSize()
      Spacer(minLength: Spacing.m)
      Text("Return to open")
        .font(.footnote)
        .foregroundStyle(tokens.fgDim)
        .fixedSize()
    }
    .padding(.horizontal, Spacing.l)
    .frame(height: FindInWorkroomBox.previewHeaderHeight)
  }

  private func gutter(_ number: Int) -> some View {
    Text(number.formatted())
      .font(.system(.callout, design: .monospaced))
      .foregroundStyle(tokens.fgDim)
      .lineLimit(1)
      .frame(width: FindInWorkroomBox.lineNumberWidth, alignment: .trailing)
  }

  private func contextLine(number: Int, text: String) -> some View {
    HStack(spacing: Spacing.m) {
      gutter(number)
      Text(text)
        .font(.system(.callout, design: .monospaced))
        .foregroundStyle(tokens.fgMuted)
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.leading, Spacing.xl)
    .padding(.trailing, Spacing.l)
    .frame(height: FindInWorkroomBox.previewLineHeight)
  }

  /// The match's own line from the result, so a long line still shows the match.
  private var matchLine: some View {
    HStack(spacing: Spacing.m) {
      gutter(match.line)
      Text(FindHighlight.attributed(match, base: tokens.fg))
        .font(.system(.callout, design: .monospaced))
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.leading, Spacing.xl)
    .padding(.trailing, Spacing.l)
    .frame(height: FindInWorkroomBox.previewLineHeight)
    .background(tokens.accentSoft)
  }
}

/// A result's text with "…" where it was cut and its matches in the system find highlight, black
/// on find-yellow, legible in light and dark themes alike.
enum FindHighlight {
  static func attributed(_ match: FileSearchMatch, base: Color) -> AttributedString {
    let text = match.text
    let length = text.utf16.count
    var result = AttributedString()
    func plain(_ part: Substring) {
      guard !part.isEmpty else { return }
      var run = AttributedString(part)
      run.foregroundColor = base
      result += run
    }
    if match.cutStart { plain("…") }
    var cursor = 0
    for range in match.ranges {
      let lower = min(max(range.lowerBound, cursor), length)
      let upper = min(max(range.upperBound, lower), length)
      guard upper > lower else { continue }
      let start = String.Index(utf16Offset: cursor, in: text)
      let low = String.Index(utf16Offset: lower, in: text)
      let high = String.Index(utf16Offset: upper, in: text)
      plain(text[start..<low])
      var hit = AttributedString(text[low..<high])
      hit.backgroundColor = Color(nsColor: .findHighlightColor)
      hit.foregroundColor = .black
      result += hit
      cursor = upper
    }
    plain(text[String.Index(utf16Offset: cursor, in: text)...])
    if match.cutEnd { plain("…") }
    return result
  }
}
