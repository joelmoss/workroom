/// A SplitMix64 generator, so generated paths are the same on every run.
struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

/// Paths shaped like a large monorepo's: folders two to nine deep under a few top-level roots,
/// names in camelCase, PascalCase, kebab-case and snake_case, common extensions, and a few very
/// long paths.
enum PathGenerator {
  private static let roots = [
    "src", "packages", "apps", "services", "libs", "macapp", "vendor", "tools", "docs", "test",
  ]
  private static let words = [
    "app", "core", "view", "model", "store", "service", "controller", "component", "util",
    "helper", "config", "settings", "user", "account", "session", "auth", "token", "request",
    "response", "router", "route", "handler", "client", "server", "api", "data", "cache", "index",
    "list", "item", "detail", "table", "form", "input", "button", "modal", "dialog", "menu",
    "layout", "page", "screen", "theme", "style", "color", "font", "icon", "image", "file",
    "tree", "node", "graph", "editor", "terminal", "workroom", "project", "git", "diff", "status",
    "log", "event", "queue", "worker", "job", "task", "test", "spec", "fixture", "mock", "stub",
    "build", "deploy", "release", "version", "schema", "migration", "query", "parser", "lexer",
  ]
  private static let extensions = [
    "swift", "ts", "tsx", "js", "json", "md", "rs", "go", "py", "rb", "css", "yml", "html", "txt",
  ]

  static func paths(count: Int, using generator: inout SeededGenerator) -> [String] {
    (0..<count).map { _ in path(using: &generator) }
  }

  private static func path(using generator: inout SeededGenerator) -> String {
    let long = Int.random(in: 0..<100, using: &generator) == 0
    let depth = long ? 9 : Int.random(in: 2...9, using: &generator)
    var components = [roots.randomElement(using: &generator)!]
    for _ in 1..<depth {
      components.append(
        name(
          words: long ? 5 : Int.random(in: 1...3, using: &generator),
          using: &generator))
    }
    let file = name(words: long ? 8 : Int.random(in: 1...4, using: &generator), using: &generator)
    components.append(file + "." + extensions.randomElement(using: &generator)!)
    return components.joined(separator: "/")
  }

  private static func name(words count: Int, using generator: inout SeededGenerator) -> String {
    let parts = (0..<count).map { _ in words.randomElement(using: &generator)! }
    switch Int.random(in: 0..<4, using: &generator) {
    case 0: return parts.joined(separator: "-")
    case 1: return parts.joined(separator: "_")
    case 2: return parts.map(\.capitalized).joined()
    default: return parts[0] + parts.dropFirst().map(\.capitalized).joined()
    }
  }
}
