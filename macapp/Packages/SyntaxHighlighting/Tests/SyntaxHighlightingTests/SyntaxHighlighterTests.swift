import XCTest

@testable import SyntaxHighlighting

/// Lane-A spike coverage + the highlighter's core contract: real tree-sitter parse → highlights
/// query → resolved spans, for a no-scanner grammar (JSON) and an **external-scanner** grammar
/// (Bash, whose `scanner.c` proves the grammar packaging links + runs). Also covers the
/// `SyntaxLanguage.grammar(forPath:)`/`grammar(forShebang:)` registry. Pure logic — no repo, no
/// temp files needed (the content is inline source strings).
final class SyntaxHighlighterTests: XCTestCase {

  // MARK: - Real parse + query (proves SPM grammar + query-bundle wiring)

  func testIgnorePatternsAndDotenvFiles() throws {
    for path in ["src/.gitignore", ".worktreeinclude"] {
      let grammar = try XCTUnwrap(SyntaxLanguage.grammar(forPath: path))
      let spans = SyntaxHighlighter.shared.spans(for: "# log\n!**/*.log\n", grammar: grammar)
      XCTAssertEqual(capture(at: 0, in: spans), "comment")
      XCTAssertEqual(capture(at: 6, in: spans), "keyword")
      XCTAssertEqual(capture(at: 7, in: spans), "operator")
      XCTAssertEqual(capture(at: 12, in: spans), "string")
    }
    for path in [".env", "app/.env.local", ".env.test.local", ".env.json", ".env.map"] {
      let grammar = try XCTUnwrap(SyntaxLanguage.grammar(forPath: path))
      let spans = SyntaxHighlighter.shared.spans(
        for: "HOST=\"localhost\"\n# dev\n", grammar: grammar)
      XCTAssertEqual(capture(at: 7, in: spans), "string", path)
      XCTAssertEqual(capture(at: 17, in: spans), "comment", path)
    }
    XCTAssertNil(SyntaxLanguage.grammar(forPath: ".environment"))
  }

  /// Dockerfiles are coloured by their own grammar under each name they go by, and a
  /// `Dockerfile.dockerignore` (BuildKit's per-Dockerfile ignore file) is not one.
  func testDockerfilesHighlightUnderEveryName() throws {
    let source = "# base\nFROM ruby:3.3 AS build\nENV PATH=\"/app\"\nWORKDIR ${APP}\n"
    for path in [
      "Dockerfile", "docker/Containerfile", "dockerfile", "Dockerfile.dev", "containerfile.prod",
      "api.Dockerfile", "web.containerfile",
    ] {
      XCTAssertEqual(SyntaxLanguage.grammar(forPath: path), .dockerfile, path)
    }
    XCTAssertNil(SyntaxLanguage.grammar(forPath: "Dockerfile.dockerignore"))
    XCTAssertNil(SyntaxLanguage.grammar(forPath: "Dockerfiles"))

    let spans = SyntaxHighlighter.shared.spans(for: source, grammar: .dockerfile)
    XCTAssertEqual(capture(at: 0, in: spans), "comment")
    XCTAssertEqual(capture(at: 7, in: spans), "keyword", "FROM")
    XCTAssertEqual(capture(at: 21, in: spans), "keyword", "AS")
    XCTAssertEqual(capture(at: 30, in: spans), "keyword", "ENV")
    XCTAssertEqual(capture(at: 40, in: spans), "string", "\"/app\"")
    XCTAssertEqual(capture(at: 46, in: spans), "keyword", "WORKDIR")
    XCTAssertEqual(capture(at: 56, in: spans), "constant", "${APP}")
  }

  func testJSONProducesHighlightSpans() {
    let json = """
      {
        "name": "workroom",
        "count": 42,
        "ok": true
      }
      """
    let spans = SyntaxHighlighter.shared.spans(for: json, grammar: .json)
    XCTAssertFalse(spans.isEmpty, "JSON should produce highlight spans from its highlights.scm")
    // A string key should be captured (string/property capture names vary by grammar; assert the
    // span exists over the `"name"` key bytes rather than the exact capture name).
    XCTAssertTrue(
      spans.contains { $0.capture.contains("string") || $0.capture.contains("property") },
      "expected a string/property capture; got \(Set(spans.map(\.capture)))")
  }

  /// Spans are ascending and non-overlapping (the resolver's contract — the byte→AttributedString
  /// mapping depends on it).
  func testSpansAreAscendingAndNonOverlapping() {
    let spans = SyntaxHighlighter.shared.spans(
      for: "{ \"a\": 1, \"b\": [true, null] }", grammar: .json)
    XCTAssertFalse(spans.isEmpty)
    for (prev, next) in zip(spans, spans.dropFirst()) {
      XCTAssertLessThanOrEqual(
        prev.byteRange.upperBound, next.byteRange.lowerBound, "spans overlap")
    }
  }

  func testEmptyContentProducesNoSpans() {
    XCTAssertTrue(SyntaxHighlighter.shared.spans(for: "", grammar: .json).isEmpty)
  }

  func testSpellCheckingHintsDoNotMaskComments() {
    for (grammar, source) in [(GrammarID.swift, "// )\n"), (.sql, "-- )\n")] {
      let spans = SyntaxHighlighter.shared.spans(for: source, grammar: grammar)
      XCTAssertEqual(capture(at: 3, in: spans), "comment", grammar.rawValue)
    }
  }

  /// The grammar+query "CI check": every bundled grammar must load its parser, link its external
  /// scanner, find its `highlights.scm`, and produce spans for a representative snippet. A miss here
  /// (mis-named query bundle, missing scanner symbol, absent highlights.scm) means that language
  /// silently renders plain — caught loudly instead.
  func testEveryGrammarLoadsAndHighlights() {
    let snippets: [GrammarID: String] = [
      .swift: "let answer = 42\n",
      .go: "package main\nfunc main() {}\n",
      .ruby: "def foo\n  1\nend\n",
      .javascript: "const x = 1\n",
      .typescript: "const x: number = 1\n",
      // The bundled TSX query covers types only (JSX itself is left plain), so give it one.
      .tsx: "const e: Foo = <div className=\"a\">hi</div>\n",
      .python: "def foo():\n    return 1\n",
      .json: "{ \"a\": 1 }\n",
      .yaml: "name: workroom\nport: 42\n",
      .toml: "name = \"workroom\"\nport = 42\n",
      .markdown: "# Title\n\nSome **text**.\n",
      .markdownInline: "Some **text** and `code`.\n",
      .bash: "set -e\necho hi\n",
      .gitignore: "*.log\n",
      .html: "<div class=\"a\">hi</div>\n",
      .css: "a { color: red; }\n",
      .sql: "SELECT id FROM users;\n",
      .make: "CC := clang\nall: main.o\n\t$(CC) -o app main.o\n",
      .dockerfile: "FROM alpine\nRUN echo hi\n",
    ]
    // Every case must have a snippet (guards against forgetting one when a grammar is added).
    XCTAssertEqual(Set(snippets.keys), Set(GrammarID.allCases))
    for grammar in GrammarID.allCases {
      let spans = SyntaxHighlighter.shared.spans(for: snippets[grammar]!, grammar: grammar)
      XCTAssertFalse(
        spans.isEmpty,
        "grammar \(grammar.rawValue) produced no spans — query bundle \(grammar.queryBundleName) "
          + "or parser/scanner likely not wired")
    }
  }

  /// Query predicates gate their patterns: Python's `((identifier) @constant (#match? @constant
  /// "^[A-Z][A-Z_]*$"))` colours `BAR` a constant and leaves `bar` alone. Also the `#eq?` and
  /// negated forms, through JavaScript's `require` and Ruby's.
  func testPredicatesGateTheirPatterns() {
    let python = "bar = 1\nBAR = 2\n"
    let spans = SyntaxHighlighter.shared.spans(for: python, grammar: .python)
    XCTAssertNotEqual(capture(at: 0, in: spans), "constant", "`bar` fails the #match? predicate")
    XCTAssertEqual(capture(at: 8, in: spans), "constant", "`BAR` passes it")

    let javascript = "require('x')\nrequired('x')\n"
    let js = SyntaxHighlighter.shared.spans(for: javascript, grammar: .javascript)
    XCTAssertEqual(capture(at: 0, in: js), "function.builtin", "#eq? @function.builtin \"require\"")
    XCTAssertEqual(capture(at: 13, in: js), "function", "`required` fails the #eq?")
  }

  /// tree-sitter-sql writes its number predicates with Lua's `%d`; a literal `%d` would match no
  /// digit and every SQL number would fall back to the string colour. (Its float pattern's `\.`
  /// reaches the regex as a bare `.`, so an integer may come out `float`; both colour as numbers.)
  func testSQLNumbersStayNumbers() {
    let spans = SyntaxHighlighter.shared.spans(for: "SELECT 42, 1.5, 'x' FROM t;\n", grammar: .sql)
    XCTAssertTrue(["number", "float"].contains(capture(at: 7, in: spans)), "42 is a number")
    XCTAssertEqual(capture(at: 11, in: spans), "float", "1.5 is a float")
    XCTAssertEqual(capture(at: 16, in: spans), "string", "'x' is not")
  }

  private func capture(at byte: Int, in spans: [HighlightSpan]) -> String? {
    spans.first { $0.byteRange.contains(byte) }?.capture
  }

  // MARK: - Captures cache key

  func testCacheKeyVariesByContentAndGrammarAndIsStable() {
    let a = SyntaxHighlighter.cacheKey(grammar: .json, content: "{\"a\":1}")
    let b = SyntaxHighlighter.cacheKey(grammar: .json, content: "{\"b\":2}")
    let c = SyntaxHighlighter.cacheKey(grammar: .bash, content: "{\"a\":1}")
    XCTAssertNotEqual(a, b, "different content ⇒ different key")
    XCTAssertNotEqual(
      a, c, "different grammar ⇒ different key (captures must not leak across langs)")
    XCTAssertEqual(a, SyntaxHighlighter.cacheKey(grammar: .json, content: "{\"a\":1}"), "stable")
  }

  func testRepeatedHighlightIsDeterministic() {
    // Same input twice (second served from the captures cache) must return identical spans.
    let json = "{ \"name\": \"workroom\", \"n\": 1 }"
    let first = SyntaxHighlighter.shared.spans(for: json, grammar: .json)
    let second = SyntaxHighlighter.shared.spans(for: json, grammar: .json)
    XCTAssertEqual(first, second)
  }

  // MARK: - Registry (SyntaxLanguage.grammar(forPath:))
  //
  // Retargeted from the deleted SyntaxLanguage.detect(newPath:oldPath:byteCount:), which had no
  // production call sites — the live diff-highlight path (DiffViewer.applyHighlight) reimplements
  // this same "new path, then old/renamed path" fallback inline via grammar(forPath:) directly
  // (it also needs shebang detection, which detect couldn't do since it took no content). These
  // tests now describe the code path that actually runs. The byte-cap invariant detect used to
  // gate locally is enforced upstream instead (GitProvider/DiffResolver, at fetch
  // time), outside this file's scope.

  func testGrammarForPathByExtension() {
    XCTAssertEqual(SyntaxLanguage.grammar(forPath: "config/app.json"), .json)
    XCTAssertEqual(SyntaxLanguage.grammar(forPath: "scripts/run.sh"), .bash)
  }

  func testGrammarForPathByFilename() {
    XCTAssertEqual(SyntaxLanguage.grammar(forPath: "home/.bashrc"), .bash)
  }

  /// Make's files by their names and its include files' extensions; a Markdown fence names it
  /// `make` or `makefile`.
  func testMakefilesAreMake() {
    for path in ["Makefile", "src/makefile", "GNUmakefile", "mk/app.mk", "rules.mak"] {
      XCTAssertEqual(SyntaxLanguage.grammar(forPath: path), .make, path)
    }
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "makefile"), .make)
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "make"), .make)
    XCTAssertNil(SyntaxLanguage.grammar(forPath: "Makefile.am"), "automake isn't Make")
  }

  /// A Makefile's parts: a comment, a variable it defines, one of Make's own, and a function.
  func testAMakefileIsColouredAsMake() {
    let makefile = "# Build\nOUT := app\n$(OUT): main.o\n\t$(CC) -o $@ $(wildcard *.o)\n"
    let spans = SyntaxHighlighter.shared.spans(for: makefile, grammar: .make)
    XCTAssertEqual(capture(at: 0, in: spans), "comment")
    XCTAssertEqual(capture(at: 8, in: spans), "constant", "OUT, the variable defined")
    let cc = makefile.utf8.count - "CC) -o $@ $(wildcard *.o)\n".utf8.count
    XCTAssertEqual(capture(at: cc, in: spans), "constant.builtin", "CC, Make's own")
    let wildcard = makefile.utf8.count - "wildcard *.o)\n".utf8.count
    XCTAssertEqual(capture(at: wildcard, in: spans), "keyword.function")
  }

  /// Make's query captures a whole value or argument as a string, after its brackets: the
  /// brackets and `$` inside one still paint as themselves, so bracket matching, which skips
  /// strings, still finds them.
  func testBracketsInsideAMakeValueAreBrackets() {
    let makefile = "OBJS := $(patsubst %.c,%.o,$(wildcard src/*.c))\n"
    let spans = SyntaxHighlighter.shared.spans(for: makefile, grammar: .make)
    let bytes = Array(makefile.utf8)
    for (index, byte) in bytes.enumerated()
    where byte == UInt8(ascii: "(") || byte == UInt8(ascii: ")") {
      XCTAssertEqual(capture(at: index, in: spans), "punctuation.bracket", "byte \(index)")
    }
    XCTAssertEqual(capture(at: 8, in: spans), "punctuation.special", "the $")
    XCTAssertEqual(capture(at: 19, in: spans), "string", "%.c stays a string")
  }

  /// A pattern capturing one node twice (Make's `((word) @clean @string.regex (#match? …))`, its
  /// `@clean` there only for the predicate) gives the node its later capture: the same "later
  /// wins" the resolver applies between patterns, whatever order the sort leaves equal captures.
  func testANodeCapturedTwiceByOnePatternTakesTheLaterCapture() {
    let makefile = "%.o: %.c\n\tcc -c $<\n"
    for _ in 0..<20 {
      let spans = SyntaxHighlighter.shared.computeSpans(for: makefile, grammar: .make)
      XCTAssertEqual(capture(at: 0, in: spans), "string.regex")
    }
  }

  func testGrammarForPathUnknownIsNil() {
    XCTAssertNil(SyntaxLanguage.grammar(forPath: "main.rs"))
  }

  func testSkipListWinsOverExtension() {
    // package-lock.json would match the json extension, but the skip-list must win → plain.
    XCTAssertNil(SyntaxLanguage.grammar(forPath: "package-lock.json"))
  }

  func testSkipMinifiedDoubleExtension() {
    XCTAssertNil(SyntaxLanguage.grammar(forPath: "dist/app.min.js"))
  }

  // MARK: - Shebang detection (extension-less scripts)

  func testShebangDirectInterpreter() {
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/bin/bash"), .bash)
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/bin/sh"), .bash)
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/zsh"), .bash)
  }

  func testShebangViaEnvAndVersionSuffix() {
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env bash"), .bash)
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env python3"), .python)
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/python3.11"), .python)
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env ruby"), .ruby)
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env node"), .javascript)
  }

  func testShebangEnvSkipsFlags() {
    // `env -S python3 -u` → the interpreter is python3, not the `-S` flag.
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env -S python3 -u"), .python)
  }

  func testShebangEnvWithNoInterpreterIsNil() {
    // `env` with nothing (or only flags) after it names no interpreter → no language.
    XCTAssertNil(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env"))
    XCTAssertNil(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env -S"))
  }

  func testShebangToleratesTrailingCR() {
    // A CRLF first line leaves a trailing `\r` on the interpreter token — must still match.
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/bin/bash\r"), .bash)
    XCTAssertEqual(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env python3\r"), .python)
  }

  func testShebangNonShebangOrUnknownIsNil() {
    XCTAssertNil(SyntaxLanguage.grammar(forShebang: "not a shebang"))
    XCTAssertNil(SyntaxLanguage.grammar(forShebang: "#!/usr/bin/env perl"))
    XCTAssertNil(SyntaxLanguage.grammar(forShebang: "#!"))
  }

  func testGrammarForPathPrefersExtensionThenShebang() {
    // A `.sh` extension wins without needing the shebang.
    XCTAssertEqual(SyntaxLanguage.grammar(forPath: "run.sh", firstLine: nil), .bash)
    // No extension, but a bash shebang → bash.
    XCTAssertEqual(
      SyntaxLanguage.grammar(forPath: "scripts/deploy", firstLine: "#!/usr/bin/env bash"), .bash)
    // No extension, no shebang → plain.
    XCTAssertNil(SyntaxLanguage.grammar(forPath: "scripts/deploy", firstLine: "echo hi"))
  }
}
