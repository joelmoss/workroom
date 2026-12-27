#if DEBUG
  import DesignSystem
  import SwiftUI

  /// The tab gallery's window (`TabGallery`): each of its tabs with what it shows under it.
  struct TabGalleryView: View {
    @State private var sections = TabGallery.sections()
    @State private var oneRow = true
    @State private var tabWidth: CGFloat = 160
    @Environment(\.themeTokens) private var tokens

    var body: some View {
      VStack(spacing: 0) {
        HStack(spacing: Spacing.xxxl) {
          Picker("Show tabs as in", selection: $oneRow) {
            Text("Title bar, every tab in one row").tag(true)
            Text("Strip above the panes").tag(false)
          }
          .pickerStyle(.segmented)
          .fixedSize()
          // Every tab in the title bar has the same width, its share of the bar's room.
          HStack {
            Text("Tab width")
            Slider(value: $tabWidth, in: TabStripMetrics.flatTabWidths)
              .frame(width: 160)
              .accessibilityLabel("Tab width")
            Text("\(Int(tabWidth))pt").monospacedDigit()
          }
          .disabled(!oneRow)
        }
        .padding(Spacing.l)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 28) {
            ForEach(sections) { section in
              VStack(alignment: .leading, spacing: Spacing.l) {
                Text(section.title).font(.headline)
                LazyVGrid(
                  columns: [
                    GridItem(.adaptive(minimum: 250), spacing: Spacing.xl, alignment: .topLeading)
                  ],
                  alignment: .leading, spacing: Spacing.xl
                ) {
                  ForEach(section.entries) {
                    TabGalleryCell(entry: $0, width: oneRow ? tabWidth.rounded() : nil)
                  }
                }
              }
            }
          }
          .padding(Spacing.xxl)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .frame(minWidth: 600, minHeight: 400)
      .background(tokens.panel)
    }
  }

  private struct TabGalleryCell: View {
    let entry: TabGallery.Entry
    /// Its width in the title bar's one row; nil for a strip's.
    let width: CGFloat?
    @State private var pointerOver = false

    var body: some View {
      VStack(alignment: .leading, spacing: 5) {
        TerminalTabChip(
          tab: entry.tab, isActive: entry.active, isHovered: entry.hovered || pointerOver,
          isDragging: entry.dragging, hasActivity: entry.unread, runState: entry.run,
          codingAgentBadge: entry.diagnosis, isPoppedOut: entry.poppedOut,
          hasUnsavedChanges: entry.unsaved, disk: entry.disk,
          twoLine: width.map {
            TwoLineTab(
              width: $0, place: entry.place,
              status: entry.repository.flatMap(VCSStatusPresentation.dot))
          },
          onClose: {}
        )
        .onHover { pointerOver = $0 }
        Text(entry.caption).font(.caption).foregroundStyle(.secondary)
      }
    }
  }
#endif
