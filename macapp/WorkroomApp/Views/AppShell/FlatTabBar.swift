import AppKit
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain

/// The title bar's tabs with Group tabs by workroom off (#1005): every tab open in the window in
/// one row, each naming its workroom, whichever target it belongs to. `WorkroomTabBar` is its
/// grouped counterpart, and the strips above the panes go while this is shown.
///
/// It reads the tabs' order and focus, never a tab's own title or status, which each tab reads for
/// itself (`FlatTabChip`), so a busy terminal re-runs its own tab and not the bar.
struct FlatTabBar: View {
  #if DEBUG
    /// How many times the body has run, read by `FlatTabBarTests`.
    static var bodyPasses = 0
  #endif
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var projectStore: ProjectStore
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.themeTokens) private var tokens

  /// `Defaults[.showTitleBarTabs]`, held here for the reason `WorkroomTabBar.showsTabs` is.
  @State private var showsTabs = Defaults[.showTitleBarTabs]
  @State private var hovered: FlatTabSlot?
  @State private var drag = TabReorderDrag<FlatTabSlot>()
  /// Where the bar and its tabs are, for telling a right-click on a tab from one beside it.
  @State private var places = Places()
  @State private var addHovering = false
  @State private var workroomsHovering = false
  /// The room the bar has, in steps, so a window resize re-runs it only as the names' room changes.
  @State private var width: CGFloat = 0
  /// The last tab clicked, so a second click soon after keeps a preview tab open, as on a strip.
  @State private var lastClick: (slot: FlatTabSlot, at: Date)?

  private let tabSpacing: CGFloat = 4
  private static let runSpace = "flatTabRun"

  /// Measurements nothing renders from.
  private final class Places {
    weak var run: NSView?
    var frames: [FlatTabSlot: CGRect] = [:]

    func isOverTab(_ screenPoint: CGPoint) -> Bool {
      guard let run, let window = run.window else { return false }
      let row = window.convertToScreen(run.convert(run.bounds, to: nil))
      let point = CGPoint(x: screenPoint.x - row.minX, y: row.maxY - screenPoint.y)
      return frames.values.contains { $0.contains(point) }
    }
  }

  var body: some View {
    #if DEBUG
      Self.bodyPasses += 1
    #endif
    let tabs = showsTabs ? store.flatTabs() : []
    let selected = store.selectedFlatTab
    return OverflowingTabScroller(
      leadingInset: 8, spacing: tabSpacing, inlineLead: 0,
      scrollTarget: showsTabs ? selected : nil, scrollSuspended: drag.isDragging
    ) { overflowing in
      run(tabs, selected: selected, overflowing: overflowing)
    } controls: {
      trailingControls
    }
    .onGeometryChange(for: CGFloat.self) {
      ($0.size.width / 20).rounded(.down) * 20
    } action: {
      width = $0
    }
    // As `WorkroomTabBar`: the window moves by the empty bar, never by a tab.
    .background(WindowMovableController(movable: !drag.isDragging && hovered == nil))
    .background(TitlebarContextMenu(isOverTab: { [places] in places.isOverTab($0) }))
    .task { await followsShowTitleBarTabs() }
    // The grouped bar's measurements would go on taking drops for tabs that aren't there.
    .onAppear {
      store.workroomTabFrames = [:]
      store.workroomTabRun = nil
    }
    .paneHost(store)
    .environmentObject(store.terminals.codingAgentManager)
  }

  /// Shows or hides the tabs as "Show tabs in the title bar" changes, faded, at once under Reduce
  /// Motion.
  private func followsShowTitleBarTabs() async {
    for await shown in Defaults.updates(.showTitleBarTabs) where shown != showsTabs {
      let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
      withAnimation(reduce ? nil : .easeInOut(duration: 0.2)) { showsTabs = shown }
    }
  }

  // MARK: The tabs

  @ViewBuilder
  private func run(_ tabs: [FlatTabItem], selected: FlatTabSlot?, overflowing: Bool) -> some View {
    let ids = tabs.map(\.slot)
    let contexts = store.flatTabContexts(tabs)
    let caps = TabStripMetrics.flatChipCaps(available: width, count: tabs.count)
    let draggedIndex = drag.id.flatMap(ids.firstIndex(of:))
    let dropIndex = drag.dropIndex(ids: ids, spacing: tabSpacing, suspendedByPaneDrag: false)
    HStack(spacing: tabSpacing) {
      ForEach(Array(tabs.enumerated()), id: \.element.id) { index, item in
        let isDragging = drag.id == item.slot
        let offsetX =
          isDragging
          ? drag.translation
          : TabReorder.gapShift(
            index: index, draggedIndex: draggedIndex, target: dropIndex,
            amount: drag.draggedWidth + tabSpacing)
        FlatTabChip(
          item: item, isActive: item.slot == selected,
          isHovered: hovered == item.slot && !drag.isDragging, isDragging: isDragging,
          showLeadingSeparator: index > 0 && !drag.isDragging
            && TabStripSeparators.between(
              ids[index - 1], item.slot, active: selected, hovered: hovered, groupOf: [:]),
          context: contexts[item.sid], caps: caps
        )
        .onHover { inside in
          if inside { hovered = item.slot } else if hovered == item.slot { hovered = nil }
        }
        .onTapGesture { click(item) }
        // In .global space, as the strips': a .local drag would read the tab's own movement.
        .gesture(
          DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
              drag.setWidths(places.frames.mapValues(\.width))
              drag.update(
                item.slot, translation: clamped(value.translation.width, ids: ids, index: index))
            }
            .onEnded { value in
              // The reorder and the drag's end in one animation, or the tab flicks back first.
              withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                if let move = drag.commit(
                  ids: ids, spacing: tabSpacing,
                  finalTranslation: clamped(value.translation.width, ids: ids, index: index))
                {
                  store.moveFlatTab(item.slot, toIndex: move.to)
                }
              }
            }
        )
        .offset(x: offsetX)
        .zIndex(isDragging ? 1 : 0)
        .animation(
          isDragging || reduceMotion ? nil : .easeInOut(duration: 0.18), value: offsetX
        )
        .id(item.slot)
      }
      // As the strips' divider: hidden by opacity, so nothing moves as it comes and goes.
      if !tabs.isEmpty {
        Rectangle()
          .fill(tokens.border)
          .frame(width: 1, height: 14)
          .padding(.leading, -2)
          .padding(.trailing, 4)
          .opacity(
            !overflowing
              && TabStripSeparators.atEdge(
                of: ids.last, active: selected, hovered: hovered, groupOf: [:])
              ? 1 : 0)
      }
    }
    .coordinateSpace(.named(Self.runSpace))
    .background { ViewAnchor { [places] in places.run = $0 } }
    // Kept out of the drag's own state until one starts: a tab changes width with its program's
    // glyph, which must not re-run the bar.
    .onPreferenceChange(FlatTabFrameKey.self) { [places] frames in
      MainActor.assumeIsolated { places.frames = frames }
    }
    // A tab that goes from under the pointer gets no hover exit, and a stale hover would keep the
    // window from dragging by its title bar.
    .onChange(of: ids) { _, ids in
      if let hovered, !ids.contains(hovered) { self.hovered = nil }
    }
  }

  private func clamped(_ translation: CGFloat, ids: [FlatTabSlot], index: Int) -> CGFloat {
    drag.clamped(translation, ids: ids, index: index, spacing: tabSpacing)
  }

  /// Selects on the first click; a second soon after on the same tab keeps a preview open (#66).
  private func click(_ item: FlatTabItem) {
    let now = Date()
    store.selectFlatTab(item)
    if let last = lastClick, last.slot == item.slot,
      now.timeIntervalSince(last.at) < NSEvent.doubleClickInterval
    {
      if let tab = item.tabID { store.terminals.persist(tab, for: item.target) }
      lastClick = nil
    } else {
      lastClick = (item.slot, now)
    }
  }

  // MARK: The buttons

  /// "+" is a new terminal, as ⌘T, now that the tabs here are terminals; the workroom pickers,
  /// which the grouped bar has as buttons, are named in the menu beside it.
  private var trailingControls: some View {
    HStack(spacing: tabSpacing) {
      Button {
        store.newTerminalInSelectedTarget()
      } label: {
        TitleBarGlyph(systemName: "plus", hovering: addHovering)
      }
      .buttonStyle(.plain)
      .onHover { addHovering = $0 }
      .padding(.leading, 2)
      .help("New terminal" + Shortcuts.shared.table.hint(for: .newTerminal))
      .accessibilityLabel("New terminal")
      .accessibilityIdentifier("NewTerminal")
      if store.sidebarHasContent {
        Menu {
          Button("Open Workroom…") { store.raiseWorkroomPicker(.open) }
            .accessibilityIdentifier("OpenWorkroom")
          if !projectStore.projects.isEmpty {
            Button("New Workroom…") { store.raiseWorkroomPicker(.new) }
              .accessibilityIdentifier("NewWorkroom")
          }
        } label: {
          TitleBarGlyph(systemName: "chevron.down", hovering: workroomsHovering)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { workroomsHovering = $0 }
        .help("Open or create a workroom")
        .accessibilityLabel("Workrooms")
        .accessibilityIdentifier("FlatTabs.workrooms")
      }
    }
    .fixedSize()
  }
}

/// One flat tab: the strip's own chip (`TerminalTabChip`) with its workroom's name after the title,
/// or a placeholder while its workroom is being created. It reads its tab's record here, so a
/// change to one tab redraws that tab.
private struct FlatTabChip: View {
  let item: FlatTabItem
  let isActive: Bool
  let isHovered: Bool
  let isDragging: Bool
  let showLeadingSeparator: Bool
  let context: OpenTabsTabContext?
  let caps: (title: CGFloat, context: CGFloat)

  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var runCommand: RunCommandController
  @EnvironmentObject private var notifications: NotificationCenterStore
  @EnvironmentObject private var codingAgentManager: TerminalCodingAgentManager
  /// Each host's program-status link, for the tooltip's "Program status: …" line (#358).
  @ObservedObject private var programStatus = ProgramStatusMonitor.shared
  @Default(.showTitleBarTabs) private var showTitleBarTabs
  @State private var showsDiagnosis = false

  private var panes: TerminalPanes { store.terminals }

  var body: some View {
    Group {
      if let id = item.tabID, let tab = panes.tab(id, for: item.target) {
        chip(tab)
      } else {
        CreatingFlatTab(
          item: item, isActive: isActive, isHovered: isHovered, isDragging: isDragging,
          showLeadingSeparator: showLeadingSeparator, caps: caps)
      }
    }
    .background {
      GeometryReader { geo in
        Color.clear.preference(
          key: FlatTabFrameKey.self, value: [item.slot: geo.frame(in: .named("flatTabRun"))])
      }
    }
  }

  private func chip(_ tab: TerminalTab) -> some View {
    TerminalTabChip(
      tab: tab, isActive: isActive, isHovered: isHovered, isDragging: isDragging,
      hasActivity: notifications.count(tab: tab.id) > 0,
      runState: runCommand.runState(ofTab: tab.id, in: item.target.id),
      showLeadingSeparator: showLeadingSeparator, isGrouped: false,
      codingAgentBadge: codingAgentManager.banners[tab.id] != nil,
      onCodingAgentTap: { showsDiagnosis = true },
      statusLines: ProgramStatusPresentation.tooltipLines(
        for: tab, of: item.target, hosts: programStatus.hosts),
      isPoppedOut: panes.detachedTabIDs.contains(tab.id),
      hasUnsavedChanges: file(tab).map(FileDocuments.shared.isDirty) ?? false,
      disk: file(tab).flatMap { FileDocuments.shared.diskStates[$0] }, context: context,
      maxTitle: caps.title, maxContext: caps.context
    ) {
      store.requestCloseTerminalTab(tab.id, for: item.target)
    }
    .popover(isPresented: $showsDiagnosis) {
      TabDiagnosisPopover(tabID: tab.id, target: item.target, panes: panes) {
        showsDiagnosis = false
      }
    }
    .tabChipContextMenu(tab: tab, target: item.target, host: store, panes: panes)
  }

  private func file(_ tab: TerminalTab) -> FileDocuments.Key? {
    guard case .file(let descriptor) = tab.content else { return nil }
    return FileDocuments.Key(file: descriptor, in: item.target)
  }
}

/// The tab of a workroom still being created, until its first terminal takes its place.
private struct CreatingFlatTab: View {
  let item: FlatTabItem
  let isActive: Bool
  let isHovered: Bool
  let isDragging: Bool
  let showLeadingSeparator: Bool
  let caps: (title: CGFloat, context: CGFloat)
  @EnvironmentObject private var store: AppStore
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    let presentation = store.workroomTabPresentation(sid: item.sid, target: item.target)
    HStack(spacing: 6) {
      Image(systemName: presentation.glyph)
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(tokens.fgMuted)
      if let reason = item.target.terminalUnavailability {
        WarningGlyph()
          .font(.system(size: 9))
          .help(reason.title)
      }
      Text(presentation.workroomName ?? "New workroom")
        .font(.callout)
        .foregroundStyle(isActive ? Color.primary : tokens.fgMuted)
        .lineLimit(1)
        .frame(maxWidth: caps.title, alignment: .leading)
      Text(presentation.primaryLabel)
        .font(.caption)
        .foregroundStyle(tokens.fgMuted)
        .lineLimit(1)
        .frame(maxWidth: caps.context, alignment: .leading)
    }
    .padding(.horizontal, 10)
    .frame(height: TabStripMetrics.chipHeight)
    .background {
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .fill(ThemeFill.tab(active: isActive, hovered: isHovered))
    }
    .overlay {
      if isActive {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .strokeBorder(tokens.fgDim, lineWidth: 1)
      }
    }
    .overlay(alignment: .leading) {
      if showLeadingSeparator {
        Rectangle().fill(tokens.border).frame(width: 1, height: 14).offset(x: -2.5)
      }
    }
    .contentShape(Rectangle())
    .help(item.target.path)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(presentation.fullTitle), being created")
    .accessibilityIdentifier("flatTab.creating")
    .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    .opacity(isDragging ? 0.8 : 1)
  }
}

/// Each flat tab's frame in the row: its width for the reorder math, and where a right-click is.
private struct FlatTabFrameKey: PreferenceKey {
  static let defaultValue: [FlatTabSlot: CGRect] = [:]
  static func reduce(
    value: inout [FlatTabSlot: CGRect], nextValue: () -> [FlatTabSlot: CGRect]
  ) {
    value.merge(nextValue()) { _, new in new }
  }
}
