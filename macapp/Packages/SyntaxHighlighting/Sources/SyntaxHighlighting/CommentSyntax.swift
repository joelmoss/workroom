import Foundation

/// How a language writes a comment (#900): a line comment such as `//`, and a block comment such
/// as `/*` and `*/`. Toggle Comment uses the line comment where there is one.
public struct CommentSyntax: Equatable, Sendable {
  public let line: String?
  public let blockStart: String?
  public let blockEnd: String?

  public static func line(_ marker: String, block: (String, String)? = nil) -> CommentSyntax {
    CommentSyntax(line: marker, blockStart: block?.0, blockEnd: block?.1)
  }

  public static func block(_ start: String, _ end: String) -> CommentSyntax {
    CommentSyntax(line: nil, blockStart: start, blockEnd: end)
  }
}

extension GrammarID {
  /// The grammar's comment markers; nil for JSON, which has none.
  public var commentSyntax: CommentSyntax? {
    switch self {
    case .swift, .go, .javascript, .typescript, .tsx: .line("//", block: ("/*", "*/"))
    case .ruby, .python, .yaml, .toml, .bash: .line("#")
    case .sql: .line("--", block: ("/*", "*/"))
    case .markdown, .markdownInline, .html: .block("<!--", "-->")
    case .css: .block("/*", "*/")
    case .json: nil
    }
  }
}

extension SyntaxLanguage {
  private static let cStyle = CommentSyntax.line("//", block: ("/*", "*/"))
  private static let hash = CommentSyntax.line("#")
  private static let markup = CommentSyntax.block("<!--", "-->")

  /// Lowercased extensions of files no grammar colours, and their comments.
  static let commentsByExtension: [String: CommentSyntax] = {
    var table: [String: CommentSyntax] = [:]
    for ext in [
      "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "java", "kt", "kts", "rs", "cs",
      "scala", "dart", "zig", "proto", "gradle", "groovy", "php", "scss", "less", "jsonc", "json5",
      "v", "sv", "glsl", "metal", "hcl", "tf",
    ] {
      table[ext] = cStyle
    }
    for ext in [
      "pl", "pm", "r", "mk", "cmake", "nix", "ex", "exs", "cr", "coffee", "ps1", "fish", "conf",
      "cfg", "ini", "env", "dockerfile", "tcl", "awk", "jl", "nim", "gitignore", "gitattributes",
    ] {
      table[ext] = hash
    }
    for ext in ["lua", "hs", "elm", "ada", "adb", "ads"] { table[ext] = .line("--") }
    // Not `.s`: assembly's comment differs by target, and `;` separates statements in GNU as.
    for ext in ["clj", "cljs", "lisp", "el", "scm", "asm"] { table[ext] = .line(";") }
    for ext in ["tex", "sty", "erl", "hrl"] { table[ext] = .line("%") }
    table["m4"] = hash
    for ext in ["xml", "svg", "plist", "xsl", "vue", "svelte"] { table[ext] = markup }
    table["vim"] = .line("\"")
    return table
  }()

  /// Names of files no grammar colours, and their comments.
  static let commentsByFilename: [String: CommentSyntax] = [
    "Makefile": hash, "makefile": hash, "GNUmakefile": hash, "Dockerfile": hash,
    "Containerfile": hash, "Procfile": hash, "Vagrantfile": hash, "CMakeLists.txt": hash,
    ".gitignore": hash, ".gitattributes": hash, ".dockerignore": hash, ".editorconfig": hash,
    ".env": hash, "Justfile": hash, "justfile": hash,
  ]

  /// The comments of the file at `path`: its grammar's (from its name, else its shebang), else
  /// those its name says, as for JSON with comments, coloured as JSON. A skip-listed file still
  /// comments as its extension says. Nil for a language with none, or one Workroom doesn't know.
  public static func commentSyntax(forPath path: String, firstLine: String? = nil)
    -> CommentSyntax?
  {
    let name = (path as NSString).lastPathComponent
    let ext = (name as NSString).pathExtension.lowercased()
    let grammar =
      grammar(forPath: path, firstLine: firstLine) ?? byFilename[name] ?? byExtension[ext]
    return grammar?.commentSyntax ?? commentsByFilename[name] ?? commentsByExtension[ext]
  }
}
