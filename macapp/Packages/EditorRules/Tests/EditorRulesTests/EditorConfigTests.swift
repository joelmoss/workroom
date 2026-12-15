import XCTest

@testable import EditorRules

final class EditorConfigFileTests: XCTestCase {
  func testCommentsAndBlankLinesAreSkippedAndKeysAndValuesLowercased() throws {
    let file = try XCTUnwrap(
      EditorConfigFile(
        parsing: """
          # top
          ; also a comment

          root = TRUE
          [*.Swift]
            Indent_Style = Space  
          indent_size=2 # not a comment
          """))
    XCTAssertTrue(file.isRoot)
    XCTAssertEqual(file.sections.count, 1)
    XCTAssertEqual(file.sections[0].pattern, "*.Swift")
    XCTAssertEqual(file.sections[0].entries.map(\.key), ["indent_style", "indent_size"])
    XCTAssertEqual(file.sections[0].entries.map(\.value), ["space", "2 # not a comment"])
  }

  func testAFileIsNotRootByDefault() throws {
    XCTAssertFalse(try XCTUnwrap(EditorConfigFile(parsing: "[*]\nindent_size = 2")).isRoot)
  }

  func testRootOnlyCountsBeforeTheFirstSection() throws {
    let file = try XCTUnwrap(EditorConfigFile(parsing: "[*]\nroot = true"))
    XCTAssertFalse(file.isRoot)
  }

  func testAnUnparsableLineBreaksTheFile() {
    XCTAssertNil(EditorConfigFile(parsing: "[*]\nthis is not a pair"))
    XCTAssertNil(EditorConfigFile(parsing: "[*\nindent_size = 2"))
  }

  func testAKeyBeforeAnySectionOtherThanRootBreaksTheFile() {
    XCTAssertNil(EditorConfigFile(parsing: "indent_size = 2\n[*]\n"))
  }

  func testAnEmptyFileHasNoSections() throws {
    let file = try XCTUnwrap(EditorConfigFile(parsing: ""))
    XCTAssertTrue(file.sections.isEmpty)
  }
}

final class EditorConfigGlobTests: XCTestCase {
  private func match(_ pattern: String, _ path: String) -> Bool {
    EditorConfigGlob(pattern).matches(path)
  }

  func testAPatternWithoutASlashMatchesTheNameAtAnyDepth() {
    XCTAssertTrue(match("*.swift", "a.swift"))
    XCTAssertTrue(match("*.swift", "x/y/a.swift"))
    XCTAssertFalse(match("*.swift", "x/y/a.rs"))
    XCTAssertTrue(match("Makefile", "sub/Makefile"))
    XCTAssertFalse(match("Makefile", "sub/Makefile.in"))
  }

  func testAPatternWithASlashIsAnchoredToTheFolder() {
    XCTAssertTrue(match("src/*.swift", "src/a.swift"))
    XCTAssertFalse(match("src/*.swift", "x/src/a.swift"))
    XCTAssertFalse(match("src/*.swift", "src/deep/a.swift"))
    XCTAssertTrue(match("/a.swift", "a.swift"))
    XCTAssertFalse(match("/a.swift", "x/a.swift"))
  }

  func testStarStopsAtSlashAndDoubleStarDoesNot() {
    XCTAssertFalse(match("a/*", "a/b/c"))
    XCTAssertTrue(match("a/**", "a/b/c"))
    XCTAssertTrue(match("a/**/c", "a/b/c"))
    XCTAssertTrue(match("a/**/c", "a/c"))
    XCTAssertTrue(match("a/**/c", "a/x/y/c"))
    XCTAssertTrue(match("**.txt", "a/b/c.txt"))
  }

  func testQuestionMatchesOneCharacterExceptSlash() {
    XCTAssertTrue(match("?.c", "a.c"))
    XCTAssertFalse(match("?.c", "ab.c"))
    XCTAssertFalse(match("a?b/c", "a/b/c"))
  }

  func testSets() {
    XCTAssertTrue(match("[ab].c", "a.c"))
    XCTAssertFalse(match("[ab].c", "c.c"))
    XCTAssertTrue(match("[a-c].c", "b.c"))
    XCTAssertFalse(match("[a-c].c", "d.c"))
    XCTAssertTrue(match("[!ab].c", "c.c"))
    XCTAssertFalse(match("[!ab].c", "a.c"))
    XCTAssertTrue(match("[\\]].c", "].c"))
  }

  func testAnUnclosedBracketIsLiteral() {
    XCTAssertTrue(match("[a.c", "[a.c"))
  }

  func testAlternatives() {
    XCTAssertTrue(match("*.{js,ts}", "a.ts"))
    XCTAssertTrue(match("*.{js,ts}", "a.js"))
    XCTAssertFalse(match("*.{js,ts}", "a.rs"))
    XCTAssertTrue(match("{a,b}/c", "b/c"))
    XCTAssertTrue(match("{,x}a", "a"))
  }

  func testNestedAlternatives() {
    XCTAssertTrue(match("f.{a,b{1,2},c}", "f.b2"))
    XCTAssertTrue(match("f.{a,b{1,2},c}", "f.c"))
    XCTAssertFalse(match("f.{a,b{1,2},c}", "f.b3"))
  }

  func testASingleBraceIsLiteral() {
    XCTAssertTrue(match("{single}", "{single}"))
    XCTAssertFalse(match("{single}", "single"))
    XCTAssertTrue(match("a{", "a{"))
  }

  func testNumberRanges() {
    XCTAssertTrue(match("f{1..3}", "f1"))
    XCTAssertTrue(match("f{1..3}", "f3"))
    XCTAssertFalse(match("f{1..3}", "f4"))
    XCTAssertFalse(match("f{1..3}", "f01"))
    XCTAssertTrue(match("f{10..12}", "f11"))
    XCTAssertFalse(match("f{10..12}", "f9"))
    XCTAssertTrue(match("f{-2..2}", "f-1"))
    XCTAssertTrue(match("f{-2..2}", "f0"))
    XCTAssertFalse(match("f{-2..2}", "f-3"))
    XCTAssertTrue(match("f{3..1}.c", "f2.c"))
    XCTAssertTrue(match("f{1..3}1", "f21"))
  }

  func testEscapes() {
    XCTAssertTrue(match("a\\*b", "a*b"))
    XCTAssertFalse(match("a\\*b", "axb"))
    XCTAssertTrue(match("\\{a,b\\}", "{a,b}"))
    XCTAssertTrue(match("a\\?", "a?"))
    XCTAssertFalse(match("a\\?", "ab"))
  }

  func testMatchingIsCaseSensitive() {
    XCTAssertFalse(match("*.Swift", "a.swift"))
  }
}

final class EditorConfigPropertiesTests: XCTestCase {
  private func props(_ path: String, _ files: [(String, String)]) -> EditorConfigProperties {
    EditorConfig.properties(forFile: path, files: files.map { (folder: $0.0, text: $0.1) })
  }

  func testFoldersAbove() {
    XCTAssertEqual(EditorConfig.folders(above: "a/b/c.swift"), ["a/b", "a", ""])
    XCTAssertEqual(EditorConfig.folders(above: "a/c.swift"), ["a", ""])
    XCTAssertEqual(EditorConfig.folders(above: "c.swift"), [""])
  }

  func testEveryKnownProperty() {
    let p = props(
      "a.swift",
      [
        (
          "",
          """
          [*]
          indent_style = space
          indent_size = 4
          tab_width = 8
          trim_trailing_whitespace = true
          insert_final_newline = false
          end_of_line = lf
          charset = utf-8
          mystery = 1
          """
        )
      ])
    XCTAssertEqual(
      p,
      EditorConfigProperties(
        indentStyle: .space, indentSize: .columns(4), tabWidth: 8,
        trimTrailingWhitespace: true, insertFinalNewline: false))
  }

  func testIndentSizeTab() {
    XCTAssertEqual(
      props("a.go", [("", "[*]\nindent_style = tab\nindent_size = tab")]).indentSize, .tab)
  }

  func testValuesAreCaseInsensitive() {
    let p = props("a", [("", "[*]\nINDENT_STYLE = TAB\ntrim_trailing_whitespace = TRUE")])
    XCTAssertEqual(p.indentStyle, .tab)
    XCTAssertEqual(p.trimTrailingWhitespace, true)
  }

  func testUnsetClearsAnEarlierValue() {
    let p = props(
      "a.md",
      [("", "[*]\nindent_size = 2\ntab_width = 4\n[*.md]\nindent_size = unset\ntab_width = unset")])
    XCTAssertNil(p.indentSize)
    XCTAssertNil(p.tabWidth)
  }

  func testUnsetInANearerFileClearsAFartherValue() {
    let p = props(
      "a/x.swift",
      [("a", "[*]\nindent_style = unset"), ("", "[*]\nindent_style = tab")])
    XCTAssertNil(p.indentStyle)
  }

  func testIncompleteWalkInheritsOnlyRulesNotOverriddenOrUnset() {
    let previous = EditorConfigProperties(
      indentSize: .columns(2), trimTrailingWhitespace: false, insertFinalNewline: true)
    let updated = EditorConfig.properties(
      forFile: "a/b/x.swift",
      files: [("a/b", "[*]\nindent_size=4\ninsert_final_newline=unset"), ("a", "broken")],
      inheriting: previous)
    XCTAssertEqual(updated, .init(indentSize: .columns(4), trimTrailingWhitespace: false))
  }

  func testInvalidValuesAreIgnoredAndKeepTheEarlierOne() {
    let p = props(
      "a",
      [
        (
          "",
          """
          [*]
          indent_size = 2
          tab_width = 4
          indent_style = space
          trim_trailing_whitespace = true
          [*]
          indent_size = 0
          tab_width = -2
          indent_style = foo
          trim_trailing_whitespace = maybe
          """
        )
      ])
    XCTAssertEqual(p.indentSize, .columns(2))
    XCTAssertEqual(p.tabWidth, 4)
    XCTAssertEqual(p.indentStyle, .space)
    XCTAssertEqual(p.trimTrailingWhitespace, true)
    XCTAssertNil(props("a", [("", "[*]\nindent_size = foo")]).indentSize)
    XCTAssertNil(props("a", [("", "[*]\nindent_size = -2")]).indentSize)
  }

  func testALaterSectionOverridesAnEarlierOne() {
    let p = props(
      "a.rb", [("", "[*]\nindent_size = 4\n[*.rb]\nindent_size = 2\n[*.py]\nindent_size = 8")])
    XCTAssertEqual(p.indentSize, .columns(2))
  }

  func testANearerFileOverridesAFartherOneAndKeepsWhatItDoesNotSet() {
    let p = props(
      "a/b/c.swift",
      [
        ("a/b", "[*.swift]\nindent_size = 2"),
        ("a", "[*]\nindent_size = 8\nindent_style = tab"),
        ("", "[*]\nindent_style = space\ntab_width = 3"),
      ])
    XCTAssertEqual(p.indentSize, .columns(2))
    XCTAssertEqual(p.indentStyle, .tab)
    XCTAssertEqual(p.tabWidth, 3)
  }

  func testPatternsAreRelativeToTheirOwnFolder() {
    let files = [("a", "[b/*.swift]\nindent_size = 2")]
    XCTAssertEqual(props("a/b/c.swift", files).indentSize, .columns(2))
    XCTAssertNil(props("a/x/b/c.swift", files).indentSize)
    XCTAssertNil(props("z/b/c.swift", files).indentSize)
  }

  func testRootStopsTheWalk() {
    let p = props(
      "a/c.swift",
      [
        ("a", "root = true\n[*]\nindent_size = 2"),
        ("", "[*]\nindent_size = 8\nindent_style = tab"),
      ])
    XCTAssertEqual(p.indentSize, .columns(2))
    XCTAssertNil(p.indentStyle)
  }

  func testABrokenFileIsSkippedAndTheOthersStillApply() {
    let p = props(
      "a/c.swift",
      [
        ("a", "[*]\ngarbage line\nindent_size = 2"),
        ("", "[*]\nindent_size = 8"),
      ])
    XCTAssertEqual(p.indentSize, .columns(8))
  }

  func testABrokenRootDoesNotStopTheWalk() {
    let p = props(
      "a/c.swift",
      [("a", "root = true\n[*\n"), ("", "[*]\nindent_size = 8")])
    XCTAssertEqual(p.indentSize, .columns(8))
  }

  func testNoFilesGiveNoProperties() {
    XCTAssertEqual(props("a", []), .none)
  }

  /// A repository's `.editorconfig` is not trusted: a width past 32 is skipped, so Tab can't be
  /// made to insert a gigabyte of spaces.
  func testAWidthPast32IsSkipped() {
    let p = props("a", [("", "[*]\nindent_size = 1000000000\ntab_width = 33")])
    XCTAssertNil(p.indentSize)
    XCTAssertNil(p.tabWidth)
    XCTAssertEqual(props("a", [("", "[*]\ntab_width = 32")]).tabWidth, 32)
  }

  /// Nor is its glob: one built to backtrack still answers at once. Plain backtracking takes
  /// minutes on this one.
  func testAPatternBuiltToBacktrackAnswersAtOnce() {
    let pattern = String(repeating: "*a", count: 14) + "b"
    let path = String(repeating: "a", count: 60)
    let started = ContinuousClock.now
    XCTAssertFalse(EditorConfigGlob(pattern).matches(path))
    XCTAssertFalse(EditorConfigGlob("{" + pattern + ",x}").matches(path))
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
  }
}
