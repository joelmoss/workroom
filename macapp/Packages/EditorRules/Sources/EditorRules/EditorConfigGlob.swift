import Foundation

/// An `.editorconfig` section glob, parsed once and matched against a path. Matching is by
/// backtracking over a small tree, so there is no regular expression to escape.
struct EditorConfigGlob: Sendable {
  private indirect enum Node: Sendable {
    case literal(Character)
    case star
    case globstar
    /// `**/` after a separator or at the start: any folders, or none.
    case globstarSlash
    case question
    case set([(Character, Character)], negated: Bool)
    case alternatives([[Node]])
    case numberRange(Int, Int)
  }

  private let nodes: [Node]
  /// A glob with no `/` matches the file's name at any depth.
  private let matchesNameOnly: Bool

  init(_ pattern: String) {
    let hasSlash = pattern.contains("/")
    matchesNameOnly = !hasSlash
    var chars = Array(pattern)
    if hasSlash, chars.first == "/" { chars.removeFirst() }
    nodes = Self.parse(chars)
  }

  /// Whether the glob matches `path`, relative to the folder of its `.editorconfig`.
  func matches(_ path: String) -> Bool {
    let target = matchesNameOnly ? String(path.split(separator: "/").last ?? "") : path
    let input = Array(target)
    let run = Run(input: input)
    return run.match(nodes, 0, 0, context: 0) { $0 == input.count }
  }

  // MARK: Parsing

  private static func parse(_ chars: [Character]) -> [Node] {
    var result: [Node] = []
    var i = 0
    while i < chars.count {
      let c = chars[i]
      switch c {
      case "\\":
        if i + 1 < chars.count {
          result.append(.literal(chars[i + 1]))
          i += 2
        } else {
          result.append(.literal(c))
          i += 1
        }
      case "*":
        if i + 1 < chars.count, chars[i + 1] == "*" {
          let atStart = i == 0 || chars[i - 1] == "/"
          if atStart, i + 2 < chars.count, chars[i + 2] == "/" {
            result.append(.globstarSlash)
            i += 3
          } else {
            result.append(.globstar)
            i += 2
          }
        } else {
          result.append(.star)
          i += 1
        }
      case "?":
        result.append(.question)
        i += 1
      case "[":
        if let (node, next) = parseSet(chars, from: i) {
          result.append(node)
          i = next
        } else {
          result.append(.literal(c))
          i += 1
        }
      case "{":
        if let (node, next) = parseBraces(chars, from: i) {
          result.append(contentsOf: node)
          i = next
        } else {
          result.append(.literal(c))
          i += 1
        }
      default:
        result.append(.literal(c))
        i += 1
      }
    }
    return result
  }

  /// A `[seq]` or `[!seq]` starting at `start`, and the index after it; nil without a closing `]`.
  private static func parseSet(_ chars: [Character], from start: Int) -> (Node, Int)? {
    var i = start + 1
    var negated = false
    if i < chars.count, chars[i] == "!" {
      negated = true
      i += 1
    }
    var items: [Character] = []
    var closed = false
    while i < chars.count {
      let c = chars[i]
      if c == "]", !items.isEmpty {
        closed = true
        break
      }
      if c == "\\", i + 1 < chars.count {
        items.append(chars[i + 1])
        i += 2
        // An escaped character can't start or end a range.
        items.append("\u{0}")
        continue
      }
      items.append(c)
      i += 1
    }
    guard closed else { return nil }
    // Escaped characters were followed by a NUL marker; fold the list into ranges.
    var pairs: [(Character, Character)] = []
    var j = 0
    while j < items.count {
      let c = items[j]
      let escaped = j + 1 < items.count && items[j + 1] == "\u{0}"
      if escaped {
        pairs.append((c, c))
        j += 2
        continue
      }
      if j + 2 < items.count, items[j + 1] == "-", items[j + 2] != "\u{0}", c <= items[j + 2] {
        pairs.append((c, items[j + 2]))
        j += 3
      } else {
        pairs.append((c, c))
        j += 1
      }
    }
    return (.set(pairs, negated: negated), i + 1)
  }

  /// A `{...}` starting at `start`, and the index after it; nil when it has no closing `}`.
  private static func parseBraces(_ chars: [Character], from start: Int) -> ([Node], Int)? {
    var depth = 0
    var i = start
    var end: Int?
    while i < chars.count {
      switch chars[i] {
      case "\\": i += 1
      case "{": depth += 1
      case "}":
        depth -= 1
        if depth == 0 { end = i }
      default: break
      }
      if end != nil { break }
      i += 1
    }
    guard let end else { return nil }
    let inner = Array(chars[(start + 1)..<end])
    if let range = numberRange(inner) { return ([.numberRange(range.0, range.1)], end + 1) }
    let parts = splitTopLevelCommas(inner)
    if parts.count == 1 {
      return ([.literal("{")] + parse(inner) + [.literal("}")], end + 1)
    }
    return ([.alternatives(parts.map(parse))], end + 1)
  }

  private static func numberRange(_ inner: [Character]) -> (Int, Int)? {
    let text = String(inner)
    guard let split = text.range(of: "..") else { return nil }
    let left = String(text[..<split.lowerBound])
    let right = String(text[split.upperBound...])
    guard isInteger(left), isInteger(right), let a = Int(left), let b = Int(right) else {
      return nil
    }
    return (min(a, b), max(a, b))
  }

  private static func isInteger(_ s: String) -> Bool {
    let digits = s.hasPrefix("-") ? s.dropFirst() : Substring(s)
    return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
  }

  private static func splitTopLevelCommas(_ chars: [Character]) -> [[Character]] {
    var parts: [[Character]] = [[]]
    var depth = 0
    var i = 0
    while i < chars.count {
      let c = chars[i]
      if c == "\\", i + 1 < chars.count {
        parts[parts.count - 1].append(c)
        parts[parts.count - 1].append(chars[i + 1])
        i += 2
        continue
      }
      if c == "{" { depth += 1 }
      if c == "}" { depth -= 1 }
      if c == ",", depth == 0 {
        parts.append([])
      } else {
        parts[parts.count - 1].append(c)
      }
      i += 1
    }
    return parts
  }

  // MARK: Matching

  /// One match of a path, remembering every state that failed so none is tried twice: a
  /// repository's `.editorconfig` is not trusted, and plain backtracking takes exponential time
  /// on a pattern like `*a*a*a*a*a*a*a*b`. A state is a node in one node list, at one place in
  /// the path, with one continuation after the list ends. A continuation is fixed by the chain of
  /// alternatives that led to the list, so that chain is its `context`, numbered as first met.
  private final class Run {
    let input: [Character]
    private var failed: Set<State> = []
    private var contexts: [ContextKey: Int] = [:]

    private struct State: Hashable {
      let context: Int
      let index: Int
      let pos: Int
    }

    private struct ContextKey: Hashable {
      let parent: Int
      let index: Int
      let branch: Int
    }

    init(input: [Character]) { self.input = input }

    func match(
      _ nodes: [Node], _ index: Int, _ pos: Int, context: Int, _ then: (Int) -> Bool
    ) -> Bool {
      guard index < nodes.count else { return then(pos) }
      let state = State(context: context, index: index, pos: pos)
      if failed.contains(state) { return false }
      if step(nodes, index, pos, context: context, then) { return true }
      failed.insert(state)
      return false
    }

    private func step(
      _ nodes: [Node], _ index: Int, _ pos: Int, context: Int, _ then: (Int) -> Bool
    ) -> Bool {
      func next(_ pos: Int) -> Bool { match(nodes, index + 1, pos, context: context, then) }
      switch nodes[index] {
      case .literal(let c):
        guard pos < input.count, input[pos] == c else { return false }
        return next(pos + 1)
      case .question:
        guard pos < input.count, input[pos] != "/" else { return false }
        return next(pos + 1)
      case .set(let pairs, let negated):
        guard pos < input.count else { return false }
        let c = input[pos]
        let inSet = pairs.contains { $0.0 <= c && c <= $0.1 }
        guard inSet != negated, !(negated && c == "/") else { return false }
        return next(pos + 1)
      case .star, .globstar:
        var isGlobstar = false
        if case .globstar = nodes[index] { isGlobstar = true }
        var limit = pos
        while limit < input.count, isGlobstar || input[limit] != "/" { limit += 1 }
        var length = limit - pos
        while length >= 0 {
          if next(pos + length) { return true }
          length -= 1
        }
        return false
      case .globstarSlash:
        if next(pos) { return true }
        var p = pos
        while p < input.count {
          if input[p] == "/", next(p + 1) { return true }
          p += 1
        }
        return false
      case .alternatives(let branches):
        for (number, branch) in branches.enumerated() {
          let key = ContextKey(parent: context, index: index, branch: number)
          let inner = contexts[key] ?? (contexts.count + 1)
          contexts[key] = inner
          if match(branch, 0, pos, context: inner, { next($0) }) { return true }
        }
        return false
      case .numberRange(let low, let high):
        var end = pos
        if end < input.count, input[end] == "-" { end += 1 }
        let digitsStart = end
        while end < input.count, input[end].isASCII, input[end].isNumber { end += 1 }
        guard end > digitsStart else { return false }
        var stop = end
        while stop > digitsStart {
          let text = String(input[pos..<stop])
          if let value = Int(text), String(value) == text, value >= low, value <= high,
            next(stop)
          {
            return true
          }
          stop -= 1
        }
        return false
      }
    }
  }
}
