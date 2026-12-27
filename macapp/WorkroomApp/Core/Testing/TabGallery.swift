#if DEBUG
  import AppKit
  import DaemonConnection
  import DesignSystem
  import Metal
  import SwiftUI
  import TerminalModel
  import WorkroomDomain
  import WorkroomVCS

  /// `-WorkroomUITestTabGallery 1`, with `-WorkroomUITestFixture 1`: a window of labelled tabs, one
  /// for every icon, mark and state a tab can have, for looking at, not for asserting on
  /// (`make app-tab-gallery`). Each is the app's own tab view (`TerminalTabChip`), given its state
  /// directly: no terminal, file or repository is behind it, and a click does nothing. The same
  /// launch shows the sidebar gallery's tabs in the main window's title bar, for the row itself.
  @MainActor
  enum TabGallery {
    private static var window: NSWindow?

    static func showIfAsked() {
      guard UITestFixture.fixtureFlag,
        UserDefaults.standard.bool(forKey: "WorkroomUITestTabGallery")
      else { return }
      let window = NSWindow(
        contentViewController: NSHostingController(rootView: TabGalleryView().themeTokensRoot()))
      window.title = "Tab Gallery"
      window.setContentSize(NSSize(width: 1180, height: 860))
      window.isReleasedWhenClosed = false
      window.center()
      window.makeKeyAndOrderFront(nil)
      Self.window = window
    }

    // MARK: The table

    /// One tab and what it shows.
    struct Entry: Identifiable {
      let id = UUID()
      let caption: String
      let tab: TerminalTab
      var active = false
      var hovered = false
      var dragging = false
      var unread = false
      var run: TabRunState?
      var diagnosis = false
      var poppedOut = false
      var unsaved = false
      var disk: FileDocument.Disk?
      var place: OpenTabsTabContext? = Self.workroom
      var repository: WorkroomStatus?

      static let workroom = OpenTabsTabContext(project: "codaset", name: .text("fix-login"))

      init(
        _ caption: String, _ tab: TerminalTab, _ change: (inout Entry) -> Void = { _ in }
      ) {
        self.caption = caption
        self.tab = tab
        change(&self)
      }
    }

    struct Section: Identifiable {
      let title: String
      let entries: [Entry]
      var id: String { title }
    }

    private static func terminal(
      _ name: String? = nil, folder: String = "/tmp", tool: String? = nil, progress: Bool? = nil,
      progressFailed: Bool = false, status: ProgramStatusRollup? = nil
    ) -> TerminalTab {
      var state = TerminalState(defaultTitle: "Terminal 1", launch: .shell, launchDirectory: folder)
      state.userTitle = name
      state.activeTool = tool.flatMap(ToolLogoRegistry.tool(forExecutableName:))
      state.progressActive = progress
      state.progressFailed = progressFailed
      state.programStatus = status
      return TerminalTab(content: .terminal(state))
    }

    private static func status(
      _ mark: SidebarGallery.Mark, stale: Bool = false, exitCode: Int32? = nil
    ) -> ProgramStatusRollup {
      let record = SidebarGallery.record(for: mark)
      let shell = exitCode.map {
        ProgramStatusRecord(
          id: "", state: mark == .failed ? .error : .done, message: "make", exitCode: $0)
      }
      return ProgramStatusRollup(
        reporting: exitCode == nil, blocked: mark == .waiting ? [record].compactMap { $0 } : [],
        error: mark == .failed ? shell ?? record : nil, working: mark == .busy,
        done: mark == .done ? shell ?? record : nil, revision: 1, stale: stale)
    }

    private static func file(_ path: String, preview: Bool = false) -> TerminalTab {
      .file(FileDescriptor(path: path, isPreview: preview))
    }

    private static func diff(_ source: DiffSource, preview: Bool = false) -> TerminalTab {
      .diff(
        DiffDescriptor(
          path: "app/models/user.rb", change: .modified, source: source, isPreview: preview))
    }

    private static func commit(preview: Bool = false) -> TerminalTab {
      .changeset(
        ChangesetDescriptor(commitID: "4c4c40f", title: "Fix the login form", isPreview: preview))
    }

    private static var image: TerminalTab? {
      let size = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm_srgb, width: 1, height: 1, mipmapped: false)
      guard let texture = MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: size) else {
        return nil
      }
      return TerminalTab(content: .inlineImage(InlineImage(texture: texture, origin: UUID())))
    }

    static func sections() -> [Section] {
      let claude = { (status: ProgramStatusRollup?) in
        terminal("Port the parser", tool: "claude", status: status)
      }
      let long = "bundle exec rspec spec/models/user_spec.rb spec/requests/sessions_spec.rb"
      return [
        Section(
          title: "The tab itself",
          entries: [
            Entry("Resting", terminal()),
            Entry("Pointer over it", terminal()) { $0.hovered = true },
            Entry("Selected", terminal()) { $0.active = true },
            Entry("Selected, pointer over it", terminal()) {
              $0.active = true
              $0.hovered = true
            },
            Entry("Being dragged", terminal()) { $0.dragging = true },
          ]),
        Section(
          title: "Where it belongs, and its repository",
          entries: [
            Entry("Workroom, no changes", terminal()),
            Entry("Project root", terminal()) {
              $0.place = OpenTabsTabContext(project: nil, name: .text("codaset"))
            },
            Entry("Terminal group", terminal()) {
              $0.place = OpenTabsTabContext(project: nil, name: .text("Ops"))
            },
            Entry("Standalone terminal", terminal()) { $0.place = nil },
            Entry("Uncommitted changes (no mark)", terminal()) {
              $0.repository = WorkroomStatus(dirty: true)
            },
            Entry("Conflicts", terminal()) { $0.repository = WorkroomStatus(conflicted: true) },
            Entry("Status unavailable", terminal()) {
              $0.repository = WorkroomStatus(failure: .unavailable)
            },
            Entry("Remote host asleep", terminal()) {
              $0.repository = WorkroomStatus(failure: .asleep)
            },
          ]),
        Section(
          title: "Program status",
          entries: [
            Entry("Idle", claude(nil)),
            Entry("Busy", claude(status(.busy))),
            Entry("Busy, reported an error", terminal(progress: true, progressFailed: true)),
            Entry("Waiting for you", claude(status(.waiting))),
            Entry("Waiting, host disconnected", claude(status(.waiting, stale: true))),
            Entry("Finished", claude(status(.done))),
            Entry("Finished, host disconnected", claude(status(.done, stale: true))),
            Entry("Stopped with an error", claude(status(.failed))),
            Entry("Shell command succeeded", terminal(status: status(.done, exitCode: 0))),
            Entry("Shell command failed", terminal(status: status(.failed, exitCode: 1))),
          ]),
        Section(
          title: "Other marks",
          entries: [
            Entry("Unread", terminal()) { $0.unread = true },
            Entry("Unread and waiting", claude(status(.waiting))) { $0.unread = true },
            Entry("Unread, command finished", terminal(status: status(.done, exitCode: 0))) {
              $0.unread = true
            },
            Entry("In its own window", terminal()) { $0.poppedOut = true },
            Entry("Diagnosis available", terminal(status: status(.failed, exitCode: 1))) {
              $0.diagnosis = true
            },
          ]),
        Section(
          title: "Run command",
          entries: [
            Entry("Running", terminal("bin/dev")) { $0.run = .running },
            Entry("Running and busy", terminal("bin/dev", progress: true)) { $0.run = .running },
            Entry("Stopping", terminal("bin/dev")) { $0.run = .stopping },
            Entry("Stopped", terminal("bin/dev")) { $0.run = .stopped },
            Entry("Failed", terminal("bin/dev")) { $0.run = .failed },
          ]),
        Section(
          title: "Files, diffs and other content",
          entries: [
            Entry("File", file("app/models/user.rb")),
            Entry("File, preview", file("app/models/user.rb", preview: true)),
            Entry("File, unsaved changes", file("app/models/user.rb")) { $0.unsaved = true },
            Entry("File, changed on disk", file("app/models/user.rb")) {
              $0.unsaved = true
              $0.disk = .changed(nil)
            },
            Entry("File, deleted on disk", file("app/models/user.rb")) {
              $0.unsaved = true
              $0.disk = .deleted
            },
            Entry("Diff", diff(.gitWorktree)),
            Entry("Diff, preview", diff(.gitWorktree, preview: true)),
            Entry("Compare with disk", diff(.unsaved)),
            Entry("Commit", commit()),
            Entry("Commit, preview", commit(preview: true)),
            Entry("Agents, some waiting", TerminalTab(content: .agents(AgentsTabState()))) {
              $0.place = nil
            },
          ] + [image.map { Entry("Image from a terminal", $0) }].compactMap { $0 }),
        Section(
          title: "Titles",
          entries: [
            Entry("Program and folder", terminal(folder: NSHomeDirectory() + "/dev/workroom")),
            Entry("Named by you", terminal("Release notes")),
            Entry("Very short", terminal("vi")),
            Entry("Long title", terminal(long)),
            Entry("Long workroom name", terminal()) {
              $0.place = OpenTabsTabContext(
                project: "codaset",
                name: .text("a-workroom-whose-name-is-long-enough-to-truncate"))
              $0.repository = WorkroomStatus(dirty: true)
            },
          ]),
        Section(
          title: "Everything at once",
          entries: [
            Entry("Terminal", terminal(long, tool: "claude", status: status(.waiting))) {
              $0.unread = true
              $0.poppedOut = true
              $0.diagnosis = true
              $0.repository = WorkroomStatus(conflicted: true)
            },
            Entry("Selected run command", terminal("bin/dev", status: status(.done))) {
              $0.active = true
              $0.run = .running
              $0.unread = true
              $0.poppedOut = true
              $0.diagnosis = true
              $0.repository = WorkroomStatus(dirty: true)
            },
          ]),
        Section(
          title: "Program logos",
          entries: ToolLogoRegistry.entries.compactMap { entry in
            guard let program = entry.executables.first,
              ToolLogoRegistry.tool(forExecutableName: program) != nil
            else { return nil }
            return Entry(entry.displayName, terminal(program, tool: program))
          }),
      ]
    }
  }

  private struct TabGalleryView: View {
    @State private var sections = TabGallery.sections()
    @State private var oneRow = true
    @State private var tabWidth: CGFloat = 160
    @Environment(\.themeTokens) private var tokens

    var body: some View {
      VStack(spacing: 0) {
        HStack(spacing: 24) {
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
        .padding(12)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 28) {
            ForEach(sections) { section in
              VStack(alignment: .leading, spacing: 12) {
                Text(section.title).font(.headline)
                LazyVGrid(
                  columns: [GridItem(.adaptive(minimum: 250), spacing: 16, alignment: .topLeading)],
                  alignment: .leading, spacing: 16
                ) {
                  ForEach(section.entries) {
                    TabGalleryCell(entry: $0, width: oneRow ? tabWidth.rounded() : nil)
                  }
                }
              }
            }
          }
          .padding(20)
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
