import Foundation
import Testing

@testable import EditorRules

@Suite("Indent detection")
struct IndentDetectionTests {
  private func lines(_ indents: [String]) -> String {
    indents.map { $0 + "x" }.joined(separator: "\n")
  }

  @Test("More tab-indented lines than space-indented is tabs")
  func tabs() {
    let text = lines(["", "\t", "\t\t", "\t", "  ", "\t", "\t"])
    #expect(IndentDetection.detect(text) == DetectedIndent(usesTabs: true, width: nil))
  }

  @Test("Spaces take the most common step: 2, 4 or 8")
  func spaceSteps() {
    let two = lines(["", "  ", "    ", "  ", "", "  ", "    ", "      "])
    #expect(IndentDetection.detect(two) == DetectedIndent(usesTabs: false, width: 2))
    let four = lines(["", "    ", "        ", "    ", "", "    ", "        "])
    #expect(IndentDetection.detect(four) == DetectedIndent(usesTabs: false, width: 4))
  }

  @Test("No step of 2, 4 or 8 leaves the width to what comes after")
  func noStep() {
    let three = lines(["", "   ", "", "   ", "", "   ", "", "   ", "", "   "])
    #expect(IndentDetection.detect(three) == DetectedIndent(usesTabs: false, width: nil))
  }

  @Test("Under 5 indented lines, detection gives way")
  func tooFew() {
    #expect(IndentDetection.detect(lines(["", "\t", "\t", "\t", "\t"])) == nil)
    #expect(IndentDetection.detect("") == nil)
  }

  @Test("Blank lines don't count")
  func blankLines() {
    let text = "x\n\t\n\t\n\t\n\t\n\t\n  y\n  y\n  y\n  y\n  y"
    #expect(IndentDetection.detect(text)?.usesTabs == false)
  }
}

@Suite("Indentation precedence")
struct IndentationPrecedenceTests {
  private let detect = EditorSettings()

  @Test(".editorconfig wins over a fixed setting, detection and the language")
  func editorConfigFirst() {
    let config = EditorConfigProperties(indentStyle: .space, indentSize: .columns(3))
    let settings = EditorSettings(indentStyle: .tab, indentWidth: 8)
    let resolved = EditorRulesResolver.indentation(
      path: "main.go", config: config, settings: settings,
      detected: DetectedIndent(usesTabs: true, width: nil))
    #expect(resolved == ResolvedIndentation(usesTabs: false, width: 3, tabWidth: 3))
  }

  @Test("A fixed setting wins over detection")
  func settingSecond() {
    let resolved = EditorRulesResolver.indentation(
      path: "a.rb", config: .none, settings: EditorSettings(indentStyle: .space, indentWidth: 6),
      detected: DetectedIndent(usesTabs: true, width: nil))
    #expect(resolved == ResolvedIndentation(usesTabs: false, width: 6, tabWidth: 4))
  }

  @Test("Detection wins over the language's default")
  func detectionThird() {
    let resolved = EditorRulesResolver.indentation(
      path: "a.rb", config: .none, settings: detect,
      detected: DetectedIndent(usesTabs: false, width: 4))
    #expect(resolved == ResolvedIndentation(usesTabs: false, width: 4, tabWidth: 4))
  }

  @Test("Each language's default, and 4 spaces for anything else")
  func languageDefaults() {
    func resolved(_ path: String) -> ResolvedIndentation {
      EditorRulesResolver.indentation(path: path, config: .none, settings: detect, detected: nil)
    }
    #expect(resolved("a/main.go").usesTabs)
    #expect(resolved("Makefile").usesTabs)
    #expect(resolved("build.mk").usesTabs)
    for path in ["a.py", "a.swift", "lib.rs", "q.sql"] {
      #expect(resolved(path) == ResolvedIndentation(usesTabs: false, width: 4, tabWidth: 4))
    }
    for path in [
      "a.rb", "Gemfile", "a.js", "a.ts", "a.tsx", "a.json", "a.yml", "a.toml", "a.html", "a.css",
      "README.md", "a.sh",
    ] {
      #expect(
        resolved(path) == ResolvedIndentation(usesTabs: false, width: 2, tabWidth: 4), "\(path)")
    }
    #expect(resolved("notes.txt") == ResolvedIndentation(usesTabs: false, width: 4, tabWidth: 4))
  }

  @Test("Detected spaces with no step take the language's width")
  func detectedSpacesNoWidth() {
    let resolved = EditorRulesResolver.indentation(
      path: "main.go", config: .none, settings: detect,
      detected: DetectedIndent(usesTabs: false, width: nil))
    #expect(resolved == ResolvedIndentation(usesTabs: false, width: 4, tabWidth: 4))
  }

  @Test("A tab is tab_width wide, else indent_size, else the setting")
  func tabWidth() {
    let settings = EditorSettings(tabWidth: 6)
    #expect(EditorRulesResolver.tabWidth(config: .none, settings: settings) == 6)
    #expect(
      EditorRulesResolver.tabWidth(
        config: EditorConfigProperties(indentSize: .columns(2)), settings: settings) == 2)
    #expect(
      EditorRulesResolver.tabWidth(
        config: EditorConfigProperties(indentSize: .columns(2), tabWidth: 8), settings: settings)
        == 8)
    #expect(
      EditorRulesResolver.tabWidth(
        config: EditorConfigProperties(indentSize: .tab), settings: settings) == 6)
  }

  @Test("indent_size = tab, or tabs with no width, indents a tab's width")
  func indentSizeTab() {
    let resolved = EditorRulesResolver.indentation(
      path: "a.c", config: EditorConfigProperties(indentStyle: .tab, tabWidth: 8),
      settings: detect, detected: nil)
    #expect(resolved == ResolvedIndentation(usesTabs: true, width: 8, tabWidth: 8))
  }

  @Test("Save rules come from .editorconfig, else the settings")
  func saveRules() {
    let on = EditorSettings(trimTrailingWhitespace: true, insertFinalNewline: true)
    #expect(EditorRulesResolver.saveRules(config: .none, settings: on) == SaveRules(true, true))
    #expect(
      EditorRulesResolver.saveRules(
        config: EditorConfigProperties(trimTrailingWhitespace: false, insertFinalNewline: false),
        settings: on) == SaveRules(false, false))
    #expect(
      EditorRulesResolver.saveRules(config: .none, settings: EditorSettings())
        == SaveRules(false, false))
  }
}

@Suite("Save rules")
struct SaveRulesTests {
  @Test("Trimming strips trailing spaces and tabs from every line, keeping line endings")
  func trim() {
    let edits = SaveRules(true, false).edits(for: "a  \r\nb\t\n  \nc ")
    #expect(SaveRules.applying(edits, to: "a  \r\nb\t\n  \nc ") == "a\r\nb\n\nc")
  }

  @Test("A final newline is added when missing, in the file's own line ending")
  func finalNewline() {
    let rules = SaveRules(false, true)
    #expect(SaveRules.applying(rules.edits(for: "a\r\nb"), to: "a\r\nb") == "a\r\nb\r\n")
    #expect(rules.edits(for: "a\n").isEmpty)
    #expect(rules.edits(for: "").isEmpty, "an empty file stays empty")
    #expect(SaveRules.applying(rules.edits(for: "a 😀"), to: "a 😀") == "a 😀\n")
  }

  @Test("Trimming a last line of only spaces leaves the line ending before it as the final one")
  func trimThenFinalNewline() {
    let rules = SaveRules(true, true)
    #expect(SaveRules.applying(rules.edits(for: "}\n    "), to: "}\n    ") == "}\n")
    #expect(SaveRules.applying(rules.edits(for: "a  "), to: "a  ") == "a\n")
    #expect(SaveRules.applying(rules.edits(for: "   "), to: "   ") == "")
  }

  @Test("Off, nothing changes")
  func off() {
    #expect(SaveRules(false, false).edits(for: "a  ").isEmpty)
  }

  @Test("A caret's line keeps its trailing whitespace, and a caret at the end gets no newline")
  func editsSpareCaretLinesAndAnEndCaret() {
    let rules = SaveRules(true, true)
    let text = "a  \nb  \nc  "
    func saved(_ carets: [Int]) -> String {
      SaveRules.applying(rules.edits(for: text, keepingLinesAt: carets), to: text)
    }
    #expect(saved([5]) == "a\nb  \nc\n")
    #expect(saved([11]) == "a\nb\nc  ")
    #expect(saved([]) == "a\nb\nc\n")
  }
}
