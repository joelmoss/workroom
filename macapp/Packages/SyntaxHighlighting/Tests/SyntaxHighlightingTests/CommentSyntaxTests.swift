import XCTest

@testable import SyntaxHighlighting

/// Toggle Comment's markers (#900): each grammar's, and a fallback by name for files with none.
final class CommentSyntaxTests: XCTestCase {
  func testEveryGrammarSaysHowItComments() {
    let expected: [GrammarID: CommentSyntax?] = [
      .swift: .line("//", block: ("/*", "*/")), .go: .line("//", block: ("/*", "*/")),
      .ruby: .line("#"), .javascript: .line("//", block: ("/*", "*/")),
      .typescript: .line("//", block: ("/*", "*/")), .tsx: .line("//", block: ("/*", "*/")),
      .python: .line("#"), .json: nil, .yaml: .line("#"), .toml: .line("#"),
      .markdown: .block("<!--", "-->"), .markdownInline: .block("<!--", "-->"),
      .bash: .line("#"), .gitignore: .line("#"), .html: .block("<!--", "-->"),
      .css: .block("/*", "*/"), .sql: .line("--", block: ("/*", "*/")), .make: .line("#"),
      .dockerfile: .line("#"),
    ]
    for grammar in GrammarID.allCases {
      XCTAssertEqual(grammar.commentSyntax, expected[grammar] ?? nil, "\(grammar)")
    }
  }

  func testFilesWithNoGrammarFallBackByName() {
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "src/lib.rs")?.line, "//")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "Justfile")?.line, "#")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: ".dockerignore")?.line, "#")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "init.lua")?.line, "--")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "a.xml")?.blockStart, "<!--")
    XCTAssertNil(SyntaxLanguage.commentSyntax(forPath: "notes.txt"))
  }

  /// JSON with comments is coloured as JSON, which has none: its own name says how it comments.
  func testJSONWithCommentsCommentsAsItsNameSays() {
    XCTAssertEqual(SyntaxLanguage.grammar(forPath: "tsconfig.jsonc"), .json)
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "tsconfig.jsonc")?.line, "//")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "a.json5")?.line, "//")
    XCTAssertNil(SyntaxLanguage.commentSyntax(forPath: "package.json"))
  }

  /// Only markers that are comments wherever the extension is used: m4's is `#`, and assembly
  /// (`.s`) differs by target, so it has none.
  func testExtensionsWhoseCommentsDifferAreLeftOut() {
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "configure.m4")?.line, "#")
    XCTAssertNil(SyntaxLanguage.commentSyntax(forPath: "start.s"))
  }

  func testSkipListedFilesStillComment() {
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "dist/app.min.js")?.line, "//")
    XCTAssertNil(SyntaxLanguage.commentSyntax(forPath: "package-lock.json"))
  }

  /// Dockerfiles comment through their grammar, under every name they go by.
  func testDockerfilesCommentWithAHash() {
    for path in ["Dockerfile", "Containerfile", "Dockerfile.dev", "api.dockerfile"] {
      XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: path)?.line, "#", path)
    }
  }

  func testAShebangPicksTheGrammar() {
    XCTAssertEqual(
      SyntaxLanguage.commentSyntax(forPath: "bin/run", firstLine: "#!/usr/bin/env python3")?.line,
      "#")
  }
}
