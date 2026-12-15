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
    weak var lastView: FileTextContainerView?

    convenience init(_ index: Int, suffix: String) {
      self.init(path: "bench\(index).\(suffix)")
    }

    init(path: String) {
      key = .init(directory: "/nowhere", path: path, location: nil)
    }

    @MainActor
    func mount(in host: NSHostingView<AnyView>, tokens: ThemeTokens) throws -> FileTextContainerView
    {
      let document = try XCTUnwrap(document)
      let editor = FileTextView(
        document: document, isEditable: document.isEditable, typography: .defaults,
        tokens: tokens, themeGeneration: 0, label: key.path, find: FileFindModel(),
        findKey: id, isFocused: true, tabID: id)
      host.rootView = AnyView(editor.themeTokensRoot())
      host.layoutSubtreeIfNeeded()
      let container = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
      container.textView.layout()
      return container
    }
  }

  /// Grow the same session twice. A zero hidden-tree budget still parses the visible file,
  /// so both runs exercise the same editor, edits, undo histories and viewport queries.
  func testInactiveFileTabs() async throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run make app-bench-file-editor")
    let repo = FileBenchmarkLink.macapp.deletingLastPathComponent()
    let files = try run(
      "git", ["ls-files", "macapp/WorkroomApp/Core/*.swift", "vcs/crates/workroomd/src/*.rs"],
      at: repo)
    let ranked = try files.split(separator: "\n").map { path in
      let url = repo.appendingPathComponent(String(path))
      return (
        path: String(path), bytes: try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      )
    }.sorted { ($0.bytes, $0.path) < ($1.bytes, $1.path) }
    let swift = ranked.filter { $0.path.hasSuffix(".swift") }
    let rust = ranked.filter { $0.path.hasSuffix(".rs") }
    guard min(swift.count, rust.count) >= 25 else { return XCTFail("Too few tracked sources") }
    // Visit all 25 size quantiles in a stride coprime to 25, mixing sizes even in the first ten.
    let mix = (0..<50).map { index in
      let language = index.isMultiple(of: 2) ? swift : rust
      let quantile = (index / 2 * 11) % 25
      return language[(2 * quantile + 1) * language.count / 50]
    }
    let tabs = mix.map { Tab(path: $0.path) }
    XCTAssertEqual(Set(tabs.map(\.key)).count, tabs.count)
    var buffers: [Int: Memory] = [:]
    for documents in [FileDocuments(syntaxBudget: 0), FileDocuments()] {
      let host = NSHostingView(rootView: AnyView(EmptyView()))
      host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
      let tokens = ThemeTokens(preview: nil)
      let keepTrees = documents.syntaxBudget > 0

      func unmount() {
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(host.firstSubview(of: FileTextContainerView.self))
      }

      func discard() {
        unmount()
        for tab in tabs {
          TerminalTabs.shared.fileEditors.remove(tab.id)
          documents.discard(tab.key)
        }
      }
      defer { discard() }

      func open(_ index: Int) async throws {
        let tab = tabs[index]
        let document = documents.document(for: tab.key)
        tab.document = document
        try autoreleasepool {
          unmount()
          // A known token at the top of every viewport, independent of the file's header.
          let data =
            try Data("// \(tab.key.path)\n".utf8)
            + Data(contentsOf: repo.appendingPathComponent(tab.key.path))
          document.apply(FileContents(data: data, access: .writable))
          XCTAssertEqual(document.status, .ready)
          let container = try tab.mount(in: host, tokens: tokens)
          tab.lastView = container
          if index.isMultiple(of: 4) {
            container.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
            container.textView.insertText("let edited = 1\n")
            XCTAssertTrue(document.isDirty)
            XCTAssertEqual(document.undoManager.undoCount, 1)
          }
        }
        if document.grammar != nil {
          try await document.waitForParse(tab.key.path)
          let colour = try XCTUnwrap(
            tokens.syntaxByCategory[document.isDirty ? .keyword : .comment])
          try await XCTUnwrap(tab.lastView).textView.waitForColour(colour, at: 0)
        }
      }

      // Use the same five Swift targets and intervening Rust tab at every size. Start with
      // no parked views; on the default budget revisit each target again while still parked.
      func switches(_ count: Int) async throws {
        let anchor = tabs[1]
        var samples: [String: FileBenchmarkSamples] = [:]
        for index in stride(from: 0, to: 10, by: 2) {
          let tab = tabs[index]
          let document = try XCTUnwrap(tab.document)
          let expected = try XCTUnwrap(
            tokens.syntaxByCategory[document.isDirty ? .keyword : .comment])
          for warm in keepTrees ? [false, true] : [false] {
            try autoreleasepool {
              unmount()
              _ = documents.document(for: anchor.key)
              anchor.lastView = try anchor.mount(in: host, tokens: tokens)
            }
            XCTAssertEqual(document.syntax != nil, keepTrees)
            let start = ContinuousClock.now
            let container = try autoreleasepool {
              unmount()
              XCTAssertTrue(documents.document(for: tab.key) === document)
              return try tab.mount(in: host, tokens: tokens)
            }
            let mounted = ContinuousClock.now
            let hit = tab.lastView === container
            tab.lastView = container
            XCTAssertEqual(hit, warm)
            let view = container.textView
            let table = view.layoutManager.colourTable
            // A retained tree can colour the viewport synchronously during mount. With
            // neither a tree nor an editor, the new view must wait for the parse.
            if !keepTrees { XCTAssertNil(table.colour(at: 0)) }
            while table.colour(at: 0) != expected, ContinuousClock.now < start + .seconds(5) {
              try await Task.sleep(for: .milliseconds(1))
            }
            let coloured = ContinuousClock.now
            XCTAssertEqual(
              table.colour(at: 0), expected,
              "Timed out waiting for the first token in \(tab.key.path) to be highlighted")
            XCTAssertEqual(document.syntax?.utf16Length, document.length)
            XCTAssertEqual(view.textStorage.string, document.snapshot)
            XCTAssertTrue(view.undoManager === document.undoManager)
            XCTAssertEqual(document.undoManager.undoCount, index.isMultiple(of: 4) ? 1 : 0)
            let kind = hit ? "editor hit" : "editor miss"
            samples[kind, default: .init()].add("mount_ms", (mounted - start) / .milliseconds(1))
            samples[kind]?.add("colour_ms", (coloured - start) / .milliseconds(1))
          }
        }
        for kind in samples.keys.sorted() {
          samples[kind]?.report(
            "switch \(count) tabs, \(kind), parse \(keepTrees ? "hit" : "miss")")
        }
      }

      try await open(0)
      try await open(1)
      discard()
      let baseline = try await memory()
      for index in tabs.indices {
        try await open(index)
        let count = index + 1
        guard [10, 25, 50].contains(count) else { continue }
        autoreleasepool { unmount() }
        let hidden = tabs.prefix(count)
        let parked = try await memory()
        let editors = hidden.filter { $0.lastView != nil }.count
        let trees = hidden.filter { $0.document?.parseSeed != nil }.count
        XCTAssertTrue(hidden.allSatisfy { $0.document != nil })
        XCTAssertEqual(documents.dirtyKeys.count, (count + 3) / 4)
        XCTAssertGreaterThan(editors, 0)
        for tab in hidden { TerminalTabs.shared.fileEditors.remove(tab.id) }
        let deadline = ContinuousClock.now + .seconds(5)
        while hidden.contains(where: { $0.lastView != nil }), ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(10))
        }
        guard hidden.allSatisfy({ $0.lastView == nil }) else {
          return XCTFail("Timed out waiting for parked editors to be released at \(count) tabs")
        }
        let bare = try await memory()
        XCTAssertEqual(hidden.filter { $0.document?.parseSeed != nil }.count, trees)
        if keepTrees {
          let text = try XCTUnwrap(buffers[count])
          let sizes = mix.prefix(count).map(\.bytes)
          print(
            "editor inactive \(count) files, \(sizes.reduce(0, +)) source bytes "
              + "(\(sizes.min()!)...\(sizes.max()!)), dirty=\(documents.dirtyKeys.count): "
              + "total \(parked - baseline); documents incl undo (zero budget) \(text); "
              + "\(trees) parses (paired estimate) \(bare - baseline - text); "
              + "\(editors) parked editors \(parked - bare)")
        } else {
          XCTAssertEqual(trees, 0)
          buffers[count] = bare - baseline
        }
        try await switches(count)
      }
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
        let container = try tab.mount(in: host, tokens: tokens)
        if views.contains(container) { hits += 1 }
        views.add(container)
        let view = container.textView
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
          + "\(sample - baseline), "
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

    // With large files, alternate between a cold tab and a recently parked one. The
    // editor may still show correct colours even when its tree has been evicted.
    var switches: [String: FileBenchmarkSamples] = [:]
    let anchor = try XCTUnwrap(tabs.last)
    try show(anchor)
    try await waitForColour(anchor)
    for tab in tabs.prefix(5) {
      for target in [tab, anchor] {
        let document = try XCTUnwrap(target.document)
        let before = hits
        let start = ContinuousClock.now
        try show(target)
        let mounted = ContinuousClock.now
        XCTAssertEqual(hits > before, target === anchor)
        let kind = hits == before ? "miss" : "hit"
        let view = try XCTUnwrap(host?.firstSubview(of: FileTextContainerView.self)?.textView)
        if suffix == "swift" {
          try await view.waitForColour(XCTUnwrap(tokens.syntaxByCategory[.keyword]), at: 0)
        }
        let ready = ContinuousClock.now
        try await waitForColour(target)
        let settled = ContinuousClock.now
        XCTAssertTrue(view.undoManager === document.undoManager)
        XCTAssertEqual(document.undoManager.undoCount, 1)
        switches[kind, default: .init()].add("mount_ms", (mounted - start) / .milliseconds(1))
        if suffix == "swift" {
          switches[kind]?.add("colour_ms", (ready - start) / .milliseconds(1))
          switches[kind]?.add("parsed_ms", (settled - start) / .milliseconds(1))
        }
      }
    }
    for (kind, samples) in switches {
      samples.report("switch 8 dirty ~2 MB \(suffix) tabs, editor \(kind)")
    }
    close(tabs)
    XCTAssertTrue(documents.dirtyKeys.isEmpty)
    XCTAssertTrue(tabs.allSatisfy { documents.existingDocument(for: $0.key) == nil })
    try await report("closed (discard)")
    host = nil
    try await report("host released")
  }

  private struct Memory: CustomStringConvertible {
    let footprint: Double
    let allocated: Double

    static func - (lhs: Self, rhs: Self) -> Self {
      Self(footprint: lhs.footprint - rhs.footprint, allocated: lhs.allocated - rhs.allocated)
    }

    var description: String {
      String(
        format: "phys_footprint %+.2f MiB, live malloc %+.2f MiB",
        footprint / 1_048_576, allocated / 1_048_576)
    }
  }

  private func memory() async throws -> Memory {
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
    return Memory(footprint: Double(usage.ri_phys_footprint), allocated: Double(stats.size_in_use))
  }
}
