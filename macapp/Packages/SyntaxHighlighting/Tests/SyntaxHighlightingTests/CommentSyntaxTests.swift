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
      .markdown: .block("<!--", "-->"), .bash: .line("#"), .html: .block("<!--", "-->"),
      .css: .block("/*", "*/"), .sql: .line("--", block: ("/*", "*/")),
    ]
    for grammar in GrammarID.allCases {
      XCTAssertEqual(grammar.commentSyntax, expected[grammar] ?? nil, "\(grammar)")
    }
  }

  func testFilesWithNoGrammarFallBackByName() {
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "src/lib.rs")?.line, "//")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "Makefile")?.line, "#")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "Dockerfile")?.line, "#")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "init.lua")?.line, "--")
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "a.xml")?.blockStart, "<!--")
    XCTAssertNil(SyntaxLanguage.commentSyntax(forPath: "notes.txt"))
  }

  func testSkipListedFilesStillComment() {
    XCTAssertEqual(SyntaxLanguage.commentSyntax(forPath: "dist/app.min.js")?.line, "//")
    XCTAssertNil(SyntaxLanguage.commentSyntax(forPath: "package-lock.json"))
  }

  func testAShebangPicksTheGrammar() {
    XCTAssertEqual(
      SyntaxLanguage.commentSyntax(forPath: "bin/run", firstLine: "#!/usr/bin/env python3")?.line,
      "#")
  }
}
