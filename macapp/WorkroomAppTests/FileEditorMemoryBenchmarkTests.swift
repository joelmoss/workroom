import AppKit
import Darwin
import DesignSystem
import SwiftUI
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

/// Retained memory at each stage of a file tab session, without a window or file service.
/// Both counters are process-wide. Freed pages can stay in the allocator's footprint, so
/// report live allocations alongside it rather than trimming the heap or gating on a delta.
@MainActor
final class FileEditorMemoryBenchmarkTests: DaemonFileIntegrationTestCase {
  func testLargeFileTabs() async throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run make app-bench-file-editor")
    // The first 2 MB of the corpus is Swift. Use identical code under both extensions.
    let source = try editorSource(limit: 2_000_000)
    for suffix in ["txt", "swift"] {
      try await exercise(suffix, source: source)
    }
  }

  private final class Tab {
    let id = UUID()
    let key: FileDocuments.Key
    weak var document: Workroom.FileDocument?

    init(_ index: Int, suffix: String) {
      key = .init(directory: "/nowhere", path: "bench\(index).\(suffix)", location: nil)
    }
  }

  private func exercise(_ suffix: String, source: Data) async throws {
    let documents = FileDocuments()
    let tabs = (1...8).map { Tab($0, suffix: suffix) }
    var host: NSHostingView<AnyView>? = NSHostingView(rootView: AnyView(EmptyView()))
    host?.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
    let tokens = ThemeTokens(preview: nil)
    let views = NSHashTable<FileTextContainerView>.weakObjects()
    var hits = 0

    func unmount() {
      guard let host else { return }
      host.rootView = AnyView(EmptyView())
      host.layoutSubtreeIfNeeded()
      XCTAssertNil(host.firstSubview(of: FileTextContainerView.self))
    }

    func show(_ tab: Tab, edit: Bool = false) throws {
      try autoreleasepool {
        unmount()
        let host = try XCTUnwrap(host)
        let document = try XCTUnwrap(tab.document)
        XCTAssertTrue(documents.document(for: tab.key) === document)
        let editor = FileTextView(
          document: document, isEditable: document.isEditable, typography: .defaults,
          tokens: tokens, themeGeneration: 0, label: tab.key.path, find: FileFindModel(),
          findKey: tab.id, isFocused: true, tabID: tab.id)
        host.rootView = AnyView(editor.themeTokensRoot())
        host.layoutSubtreeIfNeeded()
        let container = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
        if views.contains(container) { hits += 1 }
        views.add(container)
        let view = container.textView
        view.layout()
        XCTAssertEqual(view.documentRange.length, document.length)
        XCTAssertTrue(view.undoManager === document.undoManager)
        if edit {
          view.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
          view.insertText("let edited = 1\n")
          XCTAssertTrue(document.isDirty)
          XCTAssertEqual(document.undoManager.undoCount, 1)
          XCTAssertEqual(view.documentRange.length, document.length)
          XCTAssertNil(view.layoutManager.colourTable.colour(at: 0))
        }
      }
    }

    // A switch can cancel the previous tab's parse. Only the mounted editor needs to settle.
    // Its first token changes from a comment to a keyword on edit, even on a cache hit.
    func waitForColour(_ tab: Tab) async throws {
      guard suffix == "swift" else { return }
      let document = try XCTUnwrap(tab.document)
      try await document.waitForParse(tab.key.path)
      XCTAssertEqual(document.syntax?.utf16Length, document.length)
      let container = try XCTUnwrap(host?.firstSubview(of: FileTextContainerView.self))
      let expected = try XCTUnwrap(tokens.syntaxByCategory[document.isDirty ? .keyword : .comment])
      try await container.textView.waitForColour(expected, at: 0)
    }

    func open(_ tab: Tab, bytes: Int) async throws {
      // Match line density across fixtures, with independent storage for every file.
      try autoreleasepool {
        let end = try XCTUnwrap(source.prefix(bytes).lastIndex(of: 10))
        let contents = Data("// \(tab.key.path)\n".utf8) + source.prefix(end + 1)
        let document = documents.document(for: tab.key)
        document.apply(FileContents(data: contents, access: .writable))
        XCTAssertEqual(document.status, .ready)
        XCTAssertGreaterThan(document.length, bytes * 9 / 10)
        XCTAssertEqual(document.grammar != nil, suffix == "swift")
        tab.document = document
        try show(tab)
      }
      try await waitForColour(tab)
    }

    func close(_ tabs: [Tab]) {
      autoreleasepool {
        unmount()
        for tab in tabs {
          TerminalTabs.shared.fileEditors.remove(tab.id)
          documents.discard(tab.key)
        }
      }
    }

    // Warm the editor, font and grammar caches before measuring the large buffers.
    let warmup = Tab(0, suffix: suffix)
    defer { close([warmup] + tabs) }
    try await open(warmup, bytes: 16_000)
    close([warmup])
    let baseline = try await memory()

    func report(_ phase: String) async throws {
      let sample = try await memory()
      let live = tabs.filter { $0.document != nil }.count
      let retained = tabs.filter { $0.document?.parseSeed != nil }.count
      print(
        "editor memory \(suffix) \(phase) vs warm baseline: "
          + "phys_footprint \(delta(sample.footprint, baseline.footprint)), "
          + "live malloc \(delta(sample.allocated, baseline.allocated)), "
          + "live documents=\(live), live editors=\(views.allObjects.count), "
          + "retained parses (including seeds)=\(retained), "
          + "dirty=\(documents.dirtyKeys.count), cumulative cache hits=\(hits)")
    }

    for tab in tabs { try await open(tab, bytes: 2_000_000) }
    XCTAssertTrue(documents.dirtyKeys.isEmpty)
    try await report("open 8 x ~2 MB")

    // Reverse direction at either end to revisit both parked and evicted editors.
    let roundTrip = Array(tabs.dropLast().reversed()) + Array(tabs.dropFirst())
    for _ in 0..<2 {
      for tab in roundTrip {
        try show(tab)
        // Let the previous mount retire instead of queuing every switch in one frame.
        try await Task.sleep(for: .milliseconds(16))
      }
    }
    XCTAssertGreaterThan(hits, 0)
    XCTAssertLessThan(hits, 2 * roundTrip.count)
    try await waitForColour(XCTUnwrap(roundTrip.last))
    try await report("after \(2 * roundTrip.count) switches")

    for tab in tabs {
      try show(tab, edit: true)
      try await waitForColour(tab)
    }
    XCTAssertEqual(documents.dirtyKeys.count, tabs.count)
    try await report("edited")

    // Separate the cost of the editor views from that of the documents and their parses.
    unmount()
    for tab in tabs { TerminalTabs.shared.fileEditors.remove(tab.id) }
    let hiddenUnits = tabs.reduce(0) { $0 + ($1.document?.parseSeed?.utf16Length ?? 0) }
    XCTAssertLessThanOrEqual(hiddenUnits, documents.syntaxBudget)
    try await report("documents only")
    close(tabs)
    XCTAssertTrue(documents.dirtyKeys.isEmpty)
    XCTAssertTrue(tabs.allSatisfy { documents.existingDocument(for: $0.key) == nil })
    try await report("closed (discard)")
    host = nil
    try await report("host released")
  }

  private func memory() async throws -> (footprint: UInt64, allocated: UInt64) {
    // Give deferred AppKit releases and outstanding viewport queries a turn after the pools drain.
    try await Task.sleep(for: .milliseconds(100))
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
      }
    }
    XCTAssertEqual(status, 0)
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return (usage.ri_phys_footprint, UInt64(stats.size_in_use))
  }

  private func delta(_ bytes: UInt64, _ baseline: UInt64) -> String {
    String(format: "%+.2f MiB", (Double(bytes) - Double(baseline)) / 1_048_576)
  }
}
