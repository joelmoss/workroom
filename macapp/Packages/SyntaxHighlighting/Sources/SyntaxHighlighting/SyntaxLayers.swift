import Foundation
import TreeSitter

/// A file parsed with its grammar, and the other languages embedded in it parsed with theirs (a
/// Markdown file's paragraphs with the inline grammar, its code fences with the language each
/// names). Each embedded region is a layer of its own: a tree over the whole file's bytes that only
/// reads that region, so its nodes carry the file's own byte offsets.
///
/// A range's spans are the host's, with each layer's painted over them where the layer captures
/// something: the convention the bundled queries are written for. Markdown's own query clears a code
/// fence's contents (`@none`) so the language's colours start from plain; where its language isn't
/// bundled, the contents stay plain.
///
/// The regions are found when it is made. A code fence, or any other region in a language of its
/// own, is parsed then too, off the main thread with the host: one can hold thousands of lines,
/// and a range that first reached it on the main thread (a file tab colouring what is in view, or
/// bracket matching at the caret) would wait for the whole parse. A paragraph's inline text is
/// parsed only when a range first asks for it: a Markdown file has one per paragraph, thousands to
/// a megabyte, each microseconds to parse, so a file tab's cost follows the range, as the host's
/// does.
///
/// Not thread-safe: its trees are queried, and its regions parsed, by one thread at a time
/// (`SyntaxDocument` locks).
final class SyntaxLayers {
  struct Layer {
    let loaded: SyntaxHighlighter.Loaded
    let tree: OpaquePointer
    /// The bytes it reads, from its first included range's start to its last's end.
    let extent: Range<Int>
    /// The bytes it reads, ascending: its spans are cut to them, so a capture across a gap (an
    /// emphasis wrapped onto a quote's next line, over its `>`) leaves the gap the host's colour.
    let included: [Range<Int>]
  }

  /// An embedded region's immutable geometry. Its parse state is kept separately by index.
  fileprivate struct Region {
    enum State {
      case pending
      case parsed(Layer)
      /// Its grammar didn't load or its parse failed: the host's colour shows there.
      case failed

      var layer: Layer? {
        if case .parsed(let layer) = self { return layer }
        return nil
      }
    }
    let injection: Injection
    let extent: Range<Int>

    init(_ injection: Injection) {
      self.injection = injection
      // The query drops captures with no included ranges.
      extent = Int(injection.ranges[0].start_byte)..<Int(injection.ranges.last!.end_byte)
    }
  }

  let host: Layer
  let bytes: [UInt8]
  private let highlighter: SyntaxHighlighter
  /// Geometry is immutable so the next parse can read it while the view fills in lazy layers.
  private let regions: [Region]
  private var states: [Region.State]
  private var parser: OpaquePointer?

  /// Lives only for the next parse. Lock the displayed document only to look up and shallow-copy
  /// its trees. Neither the byte comparison nor editing and parsing the copies holds that lock.
  final class Previous {
    let tree: OpaquePointer
    private let layers: SyntaxLayers
    private let lock: NSLock
    private let edit: TSInputEdit?

    init?(_ layers: SyntaxLayers, lock: NSLock, grammar: GrammarID, bytes: [UInt8]) {
      guard grammar == layers.host.loaded.grammar else { return nil }
      let edit = SyntaxDocument.edit(from: layers.bytes, to: bytes)
      guard !Task.isCancelled, let copy = lock.withLock({ ts_tree_copy(layers.host.tree) })
      else { return nil }
      self.layers = layers
      self.lock = lock
      self.edit = edit
      tree = copy
      if var edit { ts_tree_edit(copy, &edit) }
    }

    deinit { ts_tree_delete(tree) }

    /// A Markdown word in a paragraph or a line of fenced code belongs to two grammars. The
    /// block grammar only supplies its boundaries. The embedded grammar still reads the new
    /// text. Never infer that from the bytes alone: check the old block tree and line context.
    fileprivate func markdownRegions(_ bytes: [UInt8]) -> [Region]? {
      guard layers.host.loaded.grammar == .markdown else { return nil }
      guard let edit else { return layers.regions }
      let start = Int(edit.start_byte)
      let oldEnd = Int(edit.old_end_byte)
      let newEnd = Int(edit.new_end_byte)
      let old = layers.bytes
      // Markdown also breaks lines at a bare CR. Tree-sitter's row/column only counts LF.
      let line = start - Int(edit.start_point.column)
      guard line < start, edit.start_point.row == edit.old_end_point.row,
        edit.start_point.row == edit.new_end_point.row,
        !old[line..<oldEnd].contains(13), !bytes[start..<newEnd].contains(13),
        !bytes[start..<newEnd].contains(0)
      else { return nil }
      // Include the preceding byte so an insertion at the very end still finds its paragraph.
      let block: (String, Int)? = lock.withLock {
        let root = ts_tree_root_node(layers.host.tree)
        guard !ts_node_has_error(root) else { return nil }
        let node = ts_node_named_descendant_for_byte_range(
          root, edit.start_byte - 1, edit.old_end_byte)
        guard !ts_node_is_null(node) else { return nil }
        let kind = String(cString: ts_node_type(node))
        if kind == "inline" {
          // ATX headings also have an inline node, but trim trailing whitespace from its title.
          let parent = ts_node_parent(node)
          guard !ts_node_is_null(parent), String(cString: ts_node_type(parent)) == "paragraph"
          else { return nil }
        }
        return (kind, Int(ts_node_start_byte(node)))
      }
      guard let (kind, nodeStart) = block else { return nil }
      if kind != "inline" && kind != "code_fence_content" {
        return renamedFence(bytes, edit: edit)
      }
      // Start after any list or quote marker on the first line. On later lines,
      // require the line itself to start with a letter after indentation. This excludes
      // changes to continuation markers and to potential closing fences.
      guard let first = old[max(line, nodeStart)..<start].first(where: { $0 != 32 && $0 != 9 }),
        Self.isLetter(first)
      else { return nil }
      if kind == "code_fence_content" { return movedRegions(edit) }
      // A paragraph starting with `[` could become a link reference definition. A pipe
      // anywhere on the line can change the header of a table (including escaped pipes).
      guard Self.isLetter(old[nodeStart]),
        !old[line...].prefix(while: { $0 != 10 && $0 != 13 }).contains(124),
        !bytes[start..<newEnd].contains(124)
      else { return nil }
      return movedRegions(edit)
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
      (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// An existing fence whose simple language name is still a single word. Ask the real
    /// injection query about just that fence, including transitions to and from unknown names.
    private func renamedFence(_ bytes: [UInt8], edit: TSInputEdit) -> [Region]? {
      let root = ts_tree_root_node(tree)
      guard !ts_node_has_error(root) else { return nil }
      let name = ts_node_named_descendant_for_byte_range(root, edit.start_byte, edit.new_end_byte)
      guard !ts_node_is_null(name), String(cString: ts_node_type(name)) == "language" else {
        return nil
      }
      let start = Int(ts_node_start_byte(name))
      let end = Int(ts_node_end_byte(name))
      let oldEnd = end + Int(edit.old_end_byte) - Int(edit.new_end_byte)
      guard start < end, start < oldEnd, end <= bytes.count, oldEnd <= layers.bytes.count,
        bytes[start..<end].allSatisfy(Self.isLetter),
        layers.bytes[start..<oldEnd].allSatisfy(Self.isLetter)
      else { return nil }
      let info = ts_node_parent(name)
      guard !ts_node_is_null(info) else { return nil }
      let fence = ts_node_parent(info)
      guard !ts_node_is_null(fence), String(cString: ts_node_type(fence)) == "fenced_code_block"
      else { return nil }
      let lower = Int(ts_node_start_byte(fence))
      let upper = Int(ts_node_end_byte(fence))
      let replacement = SyntaxLayers.injections(layers.host.loaded, root: fence, bytes: bytes)
      var regions = movedRegions(edit)
      let lo = regions.firstIndex { $0.extent.lowerBound >= lower } ?? regions.endIndex
      let hi = regions[lo...].firstIndex { $0.extent.lowerBound >= upper } ?? regions.endIndex
      regions.replaceSubrange(lo..<hi, with: replacement.map(Region.init))
      return regions
    }

    /// Move the included ranges with the enclosing syntax tree, retaining gaps for quote markers.
    private func movedRegions(_ change: TSInputEdit) -> [Region] {
      var edit = change
      guard edit.new_end_byte != edit.old_end_byte else { return layers.regions }
      var result: [Region] = []
      result.reserveCapacity(layers.regions.count)
      for region in layers.regions {
        if region.extent.upperBound < edit.start_byte {
          result.append(region)
          continue
        }
        var ranges = region.injection.ranges
        for index in ranges.indices { ts_range_edit(&ranges[index], &edit) }
        let injection = Injection(grammar: region.injection.grammar, ranges: ranges)
        result.append(Region(injection))
      }
      return result
    }

    enum Reuse {
      case unchanged(Layer)
      case reparse(OpaquePointer)
    }

    /// A disjoint region can keep its tree if its language, bytes, gaps and columns still
    /// agree. An edit inside a contiguous region can use its edited tree as a parse seed.
    fileprivate func copyLayer(for injection: Injection) -> Reuse? {
      guard let first = injection.ranges.first, let last = injection.ranges.last else { return nil }
      let extent = Int(first.start_byte)..<Int(last.end_byte)
      var delta = 0
      var shift: TSInputEdit?
      var needsParse = false
      if let edit, last.end_byte >= edit.start_byte {
        if first.start_byte > edit.new_end_byte {
          delta = Int(edit.old_end_byte) - Int(edit.new_end_byte)
        } else {
          guard injection.ranges.count == 1, first.start_byte < edit.start_byte,
            edit.new_end_byte < last.end_byte
          else { return nil }
          needsParse = true
        }
        shift = edit
      }
      let start = extent.lowerBound + delta
      let regions = layers.regions
      var low = 0
      var high = regions.count
      while low < high {
        let mid = (low + high) / 2
        if regions[mid].extent.lowerBound < start { low = mid + 1 } else { high = mid }
      }
      guard low < regions.count else { return nil }
      let candidate = regions[low]
      guard candidate.extent.lowerBound == start,
        candidate.injection.grammar == injection.grammar,
        candidate.injection.ranges.count == injection.ranges.count
      else { return nil }
      for (original, new) in zip(candidate.injection.ranges, injection.ranges) {
        var old = original
        if needsParse, var edit { ts_range_edit(&old, &edit) }
        guard Int(old.start_byte) == Int(new.start_byte) + delta,
          Int(old.end_byte) == Int(new.end_byte) + delta,
          old.start_point.column == new.start_point.column
        else { return nil }
      }
      let copy: (SyntaxHighlighter.Loaded, OpaquePointer)? = lock.withLock {
        guard let layer = layers.states[low].layer, let tree = ts_tree_copy(layer.tree) else {
          return nil
        }
        return (layer.loaded, tree)
      }
      guard let (loaded, tree) = copy else { return nil }
      if var shift { ts_tree_edit(tree, &shift) }
      if needsParse { return .reparse(tree) }
      let included = injection.ranges.map { Int($0.start_byte)..<Int($0.end_byte) }
      return .unchanged(Layer(loaded: loaded, tree: tree, extent: extent, included: included))
    }
  }

  /// Parses `bytes` with `grammar`, and finds the regions its injections name. Nil when the
  /// grammar doesn't load or the parse fails. A region whose language isn't bundled, or whose
  /// parse fails, is left to the host.
  init?(
    bytes: [UInt8], grammar: GrammarID, highlighter: SyntaxHighlighter,
    previous: Previous? = nil, cancellable: Bool = false
  ) {
    guard let loaded = highlighter.load(grammar) else { return nil }
    self.bytes = bytes
    self.highlighter = highlighter
    let tree: OpaquePointer
    if let previous, let moved = previous.markdownRegions(bytes),
      let copy = ts_tree_copy(previous.tree)
    {
      tree = copy
      regions = moved
    } else {
      guard
        let parsed = SyntaxHighlighter.parse(
          bytes, language: loaded.language, oldTree: previous?.tree, cancellable: cancellable)
      else { return nil }
      tree = parsed
      regions = Self.injections(
        loaded, root: ts_tree_root_node(tree), bytes: bytes, cancellable: cancellable
      )
      .map(Region.init)
      .sorted { $0.extent.lowerBound < $1.extent.lowerBound }
    }
    host = Layer(loaded: loaded, tree: tree, extent: 0..<bytes.count, included: [0..<bytes.count])
    states = Array(repeating: .pending, count: regions.count)
    for index in regions.indices where regions[index].injection.grammar != .markdownInline {
      if cancellable && Task.isCancelled { break }
      switch previous?.copyLayer(for: regions[index].injection) {
      case .unchanged(let copy):
        states[index] = .parsed(copy)
      case .reparse(let seed):
        _ = layer(at: index, oldTree: seed, cancellable: cancellable)
        ts_tree_delete(seed)
      case nil:
        _ = layer(at: index, cancellable: cancellable)
      }
    }
  }

  /// Only made at last release, when no query can still use these pointers. Hand off the
  /// arrays as-is so even releasing the ranges and finding lazy trees happens off the main thread.
  private struct Cleanup: @unchecked Sendable {
    let tree: OpaquePointer
    let regions: [Region]
    let states: [Region.State]
    let parser: OpaquePointer?

    func destroy() {
      ts_tree_delete(tree)
      for state in states { if let layer = state.layer { ts_tree_delete(layer.tree) } }
      if let parser { ts_parser_delete(parser) }
    }
  }

  private static let cleanupQueue = DispatchQueue(
    label: "SyntaxHighlighting.treeCleanup", qos: .utility)

  deinit {
    let cleanup = Cleanup(tree: host.tree, regions: regions, states: states, parser: parser)
    // A superseded Markdown build may already own many complete parts. Let its replacement
    // start without waiting for every embedded tree to be destroyed.
    if Thread.isMainThread || (host.loaded.grammar == .markdown && Task.isCancelled) {
      Self.cleanupQueue.async { cleanup.destroy() }
    } else {
      // Background parses can reclaim their memory immediately, without queuing behind others.
      cleanup.destroy()
    }
  }

  /// The embedded layers parsed so far, ascending. For tests.
  var injected: [Layer] { states.compactMap(\.layer) }

  /// The resolved spans in `range` (the whole file when nil): ascending, not overlapping, cut to it.
  /// Parses the inline regions it reaches that no earlier range did.
  func spans(in range: Range<Int>? = nil) -> [HighlightSpan] {
    let range = (range ?? 0..<bytes.count).clamped(to: 0..<bytes.count)
    let base = SyntaxHighlighter.resolve(
      host.loaded, root: ts_tree_root_node(host.tree), bytes: bytes, in: range)
    var top: [HighlightSpan] = []
    for index in regions.indices where regions[index].extent.overlaps(range) {
      guard let layer = layer(at: index) else { continue }
      let spans = SyntaxHighlighter.resolve(
        layer.loaded, root: ts_tree_root_node(layer.tree), bytes: bytes,
        in: layer.extent.clamped(to: range))
      top += Self.cut(spans, to: layer.included)
    }
    return Self.overlay(top, on: base, in: range)
  }

  /// Region `index`'s layer, parsing it the first time.
  private func layer(at index: Int, oldTree: OpaquePointer? = nil, cancellable: Bool = false)
    -> Layer?
  {
    switch states[index] {
    case .parsed(let layer): return layer
    case .failed: return nil
    case .pending: break
    }
    if parser == nil { parser = ts_parser_new() }
    let region = regions[index]
    let layer = parser.flatMap {
      Self.parse(
        region.injection, extent: region.extent, with: $0, bytes, highlighter,
        oldTree: oldTree, cancellable: cancellable)
    }
    states[index] = layer.map(Region.State.parsed) ?? .failed
    return layer
  }

  /// `spans`, both ascending, cut to the parts inside `included`.
  static func cut(_ spans: [HighlightSpan], to included: [Range<Int>]) -> [HighlightSpan] {
    guard included.count > 1 else { return spans }
    var cut: [HighlightSpan] = []
    var first = 0
    for span in spans {
      while first < included.count, included[first].upperBound <= span.byteRange.lowerBound {
        first += 1
      }
      var index = first
      while index < included.count, included[index].lowerBound < span.byteRange.upperBound {
        let part = span.byteRange.clamped(to: included[index])
        if !part.isEmpty { cut.append(HighlightSpan(byteRange: part, capture: span.capture)) }
        index += 1
      }
    }
    return cut
  }

  // MARK: Finding the layers

  /// One region the injections query found: the language, and the byte ranges it reads.
  struct Injection: Equatable {
    let grammar: GrammarID
    let ranges: [TSRange]

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.grammar == rhs.grammar
        && lhs.ranges.map { $0.start_byte..<$0.end_byte }
          == rhs.ranges.map { $0.start_byte..<$0.end_byte }
    }
  }

  /// `injection` parsed with its grammar over its ranges only; nil when the grammar doesn't load
  /// or the parse fails.
  private static func parse(
    _ injection: Injection, extent: Range<Int>, with parser: OpaquePointer, _ bytes: [UInt8],
    _ highlighter: SyntaxHighlighter, oldTree: OpaquePointer?, cancellable: Bool
  ) -> Layer? {
    guard let language = highlighter.load(injection.grammar),
      ts_parser_set_language(parser, language.language)
    else { return nil }
    let included = injection.ranges.withUnsafeBufferPointer {
      ts_parser_set_included_ranges(parser, $0.baseAddress, UInt32($0.count))
    }
    guard included else { return nil }
    let tree = SyntaxHighlighter.parse(
      bytes, with: parser, oldTree: oldTree, cancellable: cancellable)
    let ranges = injection.ranges.map { Int($0.start_byte)..<Int($0.end_byte) }
    return tree.map { Layer(loaded: language, tree: $0, extent: extent, included: ranges) }
  }

  /// The regions `loaded`'s injections query names in the tree at `root`, in the order found.
  /// Each match is a region of its own: none of the queries run combines matches.
  static func injections(
    _ loaded: SyntaxHighlighter.Loaded, root: TSNode, bytes: [UInt8], cancellable: Bool = false
  ) -> [Injection] {
    guard let injections = loaded.injections, let contentID = injections.content,
      let cursor = ts_query_cursor_new()
    else { return [] }
    defer { ts_query_cursor_delete(cursor) }
    ts_query_cursor_exec(cursor, injections.query, root)

    // Resolve the query's fixed language names once, not once per Markdown paragraph.
    let fixed = injections.setLanguage.map { name in
      name.flatMap { SyntaxLanguage.grammar(forInjectionName: $0) }
    }
    var found: [Injection] = []
    var match = TSQueryMatch()
    while ts_query_cursor_next_match(cursor, &match) {
      if cancellable && Task.isCancelled { return [] }
      let captures = UnsafeBufferPointer(start: match.captures, count: Int(match.capture_count))
      let pattern = Int(match.pattern_index)
      guard injections.predicates[pattern].allSatisfy({ $0.allows(captures, in: bytes) }) else {
        continue
      }
      let language: GrammarID?
      if let named = captures.first(where: { $0.index == injections.language }) {
        language = SyntaxLanguage.grammar(forInjectionName: text(of: named.node, in: bytes))
      } else {
        language = fixed[pattern]
      }
      guard let named = language else { continue }
      for capture in captures where capture.index == contentID {
        let grammar: GrammarID
        if loaded.grammar == .html {
          guard let typed = htmlGrammar(of: capture.node, named: named, bytes: bytes) else {
            continue
          }
          grammar = typed
        } else {
          grammar = named
        }
        let ranges = contentRanges(
          capture.node, includingChildren: injections.includeChildren[pattern])
        if !ranges.isEmpty { found.append(Injection(grammar: grammar, ranges: ranges)) }
      }
    }
    return found
  }

  /// The language of an HTML `<script>` or `<style>` element's text, `content`, by the element's
  /// `type`. HTML's injections query names JavaScript for every script and CSS for every style, so
  /// a `<script type="application/json">` would take JavaScript's colours and a template
  /// (`text/x-template`) would too. Nil leaves the text the host's.
  private static func htmlGrammar(of content: TSNode, named: GrammarID, bytes: [UInt8])
    -> GrammarID?
  {
    let element = ts_node_parent(content)
    guard !ts_node_is_null(element) else { return named }
    var type = ""
    let tag = ts_node_named_child(element, 0)
    if !ts_node_is_null(tag), String(cString: ts_node_type(tag)) == "start_tag" {
      for index in 0..<ts_node_named_child_count(tag) {
        let attribute = ts_node_named_child(tag, index)
        guard String(cString: ts_node_type(attribute)) == "attribute",
          ts_node_named_child_count(attribute) == 2,
          text(of: ts_node_named_child(attribute, 0), in: bytes).lowercased() == "type"
        else { continue }
        var value = ts_node_named_child(attribute, 1)
        if String(cString: ts_node_type(value)) == "quoted_attribute_value" {
          value = ts_node_named_child(value, 0)
        }
        type = ts_node_is_null(value) ? "" : text(of: value, in: bytes)
        break
      }
    }
    let essence = (type.split(separator: ";", maxSplits: 1).first ?? "")
      .trimmingCharacters(in: .whitespaces).lowercased()
    if essence.isEmpty { return named }
    switch named {
    case .javascript:
      if essence == "module" || javaScriptTypes.contains(essence) { return .javascript }
      if essence == "importmap" || essence == "speculationrules" || essence == "application/json"
        || essence == "text/json" || essence.hasSuffix("+json")
      {
        return .json
      }
      return nil
    case .css:
      return essence == "text/css" ? .css : nil
    default:
      return named
    }
  }

  /// The MIME types HTML runs as classic JavaScript.
  private static let javaScriptTypes: Set<String> = [
    "text/javascript", "application/javascript", "application/ecmascript", "text/ecmascript",
    "application/x-javascript", "application/x-ecmascript", "text/x-javascript",
    "text/x-ecmascript", "text/jscript", "text/livescript", "text/javascript1.0",
    "text/javascript1.1", "text/javascript1.2", "text/javascript1.3", "text/javascript1.4",
    "text/javascript1.5",
  ]

  /// The ranges of `node` a layer reads: all of it, or with `includingChildren` false, the gaps
  /// between its named children (a block quote's `>` markers, `block_continuation` nodes inside a
  /// paragraph's `inline`, are no part of its inline text). Anonymous children stay: Markdown's
  /// block grammar marks an `inline`'s backticks and brackets as tokens of its own, and the inline
  /// grammar needs them.
  static func contentRanges(_ node: TSNode, includingChildren: Bool) -> [TSRange] {
    let count = ts_node_named_child_count(node)
    let nodeStart = (ts_node_start_byte(node), ts_node_start_point(node))
    let nodeEnd = (ts_node_end_byte(node), ts_node_end_point(node))
    guard !includingChildren, count > 0 else { return [range(from: nodeStart, to: nodeEnd)] }
    var ranges: [TSRange] = []
    var start = nodeStart
    for index in 0..<count {
      let child = ts_node_named_child(node, index)
      // The Markdown scanner emits a zero-width continuation on ordinary fenced lines. It
      // takes out no bytes. Splitting there makes each lexer seek scan every preceding line.
      if ts_node_start_byte(child) == ts_node_end_byte(child) { continue }
      let childStart = (ts_node_start_byte(child), ts_node_start_point(child))
      if childStart.0 > start.0 { ranges.append(range(from: start, to: childStart)) }
      start = (ts_node_end_byte(child), ts_node_end_point(child))
    }
    if nodeEnd.0 > start.0 { ranges.append(range(from: start, to: nodeEnd)) }
    return ranges
  }

  private static func range(
    from start: (UInt32, TSPoint), to end: (UInt32, TSPoint)
  ) -> TSRange {
    TSRange(start_point: start.1, end_point: end.1, start_byte: start.0, end_byte: end.0)
  }

  private static func text(of node: TSNode, in bytes: [UInt8]) -> String {
    let lo = Int(ts_node_start_byte(node))
    let hi = min(Int(ts_node_end_byte(node)), bytes.count)
    return lo < hi ? String(decoding: bytes[lo..<hi], as: UTF8.self) : ""
  }

  // MARK: Painting the layers together

  /// `top` painted over `base` within `range`: where a top span is, it wins; elsewhere `base`
  /// shows. Both ascending and cut to `range`; the result is too, and coalesced.
  static func overlay(
    _ top: [HighlightSpan], on base: [HighlightSpan], in range: Range<Int>
  ) -> [HighlightSpan] {
    guard !top.isEmpty, !range.isEmpty else { return base }
    var names: [String] = []
    var ids: [String: UInt16] = [:]
    var paint = [UInt16](repeating: 0, count: range.count)
    for span in base + top {
      let id: UInt16
      if let known = ids[span.capture] {
        id = known
      } else {
        names.append(span.capture)
        id = UInt16(names.count)
        ids[span.capture] = id
      }
      let lo = max(span.byteRange.lowerBound, range.lowerBound) - range.lowerBound
      let hi = min(span.byteRange.upperBound, range.upperBound) - range.lowerBound
      if lo < hi { for i in lo..<hi { paint[i] = id } }
    }
    var spans: [HighlightSpan] = []
    var i = 0
    while i < paint.count {
      let id = paint[i]
      var j = i + 1
      while j < paint.count, paint[j] == id { j += 1 }
      if id != 0 {
        spans.append(
          HighlightSpan(
            byteRange: range.lowerBound + i..<range.lowerBound + j,
            capture: names[Int(id) - 1]))
      }
      i = j
    }
    return spans
  }
}
