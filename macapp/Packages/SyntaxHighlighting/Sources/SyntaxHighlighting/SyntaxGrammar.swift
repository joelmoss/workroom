import Foundation
// Bundled tree-sitter grammars. Each `import` links one grammar's C parser (+ any `src/scanner.c`
// external scanner) and copies its `queries/` into an SPM resource bundle. Adding a language =
// pin the package in Package.swift, import it here, add a `GrammarID` case with its `tree_sitter_*`
// pointer + query-bundle name, and map its extensions/filenames below.
import TreeSitterBash
import TreeSitterCSS
import TreeSitterDockerfile
import TreeSitterGitignore
import TreeSitterGo
import TreeSitterHTML
import TreeSitterJSON
import TreeSitterJavaScript
import TreeSitterMake
import TreeSitterMarkdown
import TreeSitterMarkdownInline
import TreeSitterPython
import TreeSitterRuby
import TreeSitterSql
import TreeSitterSwift
import TreeSitterTOML
import TreeSitterTSX
import TreeSitterTypeScript
import TreeSitterYAML

/// A bundled grammar. New-file content is parsed with this grammar and the highlight captures drive
/// the colours. Phase 1 ships ~14 languages; everything else (and the skip-list) renders plain.
public enum GrammarID: String, CaseIterable, Sendable {
  case swift, go, ruby, javascript, typescript, tsx, python, json, yaml, toml, markdown, bash, html,
    css, sql, make, gitignore, dockerfile
  /// Markdown's inline grammar (emphasis, code spans, links): never a file's own, only run inside
  /// a Markdown file's paragraphs and headings by its injections. Named as the injection names it.
  case markdownInline = "markdown_inline"

  /// Whether the grammar's `injections.scm` is run: other languages embedded in its files are
  /// parsed with their own grammars and coloured over it. Markdown's and HTML's so far: Markdown's
  /// paragraphs need the inline grammar and its fenced code blocks name their language; HTML's
  /// `<style>` and `<script>` contents are CSS and JavaScript (or JSON, by the script's `type`).
  /// Injected layers don't run their own injections.
  var runsInjections: Bool { self == .markdown || self == .html }

  /// Nodes whose captures paint beneath every other capture of the grammar, wherever their pattern
  /// sits in its query: Make's query captures a whole value or argument (`text`) as a string after
  /// its brackets and `$`, so without this `$(wildcard …)` inside a value is all string, its
  /// brackets coloured as one and skipped by bracket matching.
  var underlaidNodeTypes: Set<String> { self == .make ? ["text"] : [] }

  /// The grammar's nested captures paint innermost last, whatever their patterns' order: Markdown's
  /// inline query lists `(emphasis)` before `(strong_emphasis)`, so italic inside bold would take
  /// the bold colour. Captures of `skippedNodeTypes` are left out, so an emphasis's `*` and `_`
  /// take its colour rather than painting over it as punctuation.
  var paintsInnermostLast: Bool { self == .markdownInline }
  var skippedNodeTypes: Set<String> { self == .markdownInline ? ["emphasis_delimiter"] : [] }

  /// The tree-sitter `TSLanguage` pointer from the grammar's C entry point.
  var tsLanguage: OpaquePointer {
    switch self {
    case .swift: return tree_sitter_swift()
    case .go: return tree_sitter_go()
    case .ruby: return tree_sitter_ruby()
    case .javascript: return tree_sitter_javascript()
    case .typescript: return tree_sitter_typescript()
    case .tsx: return tree_sitter_tsx()
    case .python: return tree_sitter_python()
    case .json: return tree_sitter_json()
    case .yaml: return tree_sitter_yaml()
    case .toml: return tree_sitter_toml()
    case .markdown: return tree_sitter_markdown()
    case .markdownInline: return tree_sitter_markdown_inline()
    case .bash: return tree_sitter_bash()
    case .html: return tree_sitter_html()
    case .css: return tree_sitter_css()
    case .sql: return tree_sitter_sql()
    case .make: return tree_sitter_make()
    case .gitignore: return tree_sitter_gitignore()
    case .dockerfile: return tree_sitter_dockerfile()
    }
  }

  /// The SPM resource-bundle directory name (`<package>_<target>`) holding this grammar's
  /// `queries/highlights.scm`. Usually `TreeSitter<X>_TreeSitter<X>`, but two grammars differ: TSX
  /// is a second target inside the TypeScript *package*, and SQL's module is `TreeSitterSql`.
  var queryBundleName: String {
    switch self {
    case .swift: return "TreeSitterSwift_TreeSitterSwift"
    case .go: return "TreeSitterGo_TreeSitterGo"
    case .ruby: return "TreeSitterRuby_TreeSitterRuby"
    case .javascript: return "TreeSitterJavaScript_TreeSitterJavaScript"
    case .typescript: return "TreeSitterTypeScript_TreeSitterTypeScript"
    case .tsx: return "TreeSitterTypeScript_TreeSitterTSX"
    case .python: return "TreeSitterPython_TreeSitterPython"
    case .json: return "TreeSitterJSON_TreeSitterJSON"
    case .yaml: return "TreeSitterYAML_TreeSitterYAML"
    case .toml: return "TreeSitterTOML_TreeSitterTOML"
    case .markdown: return "TreeSitterMarkdown_TreeSitterMarkdown"
    case .markdownInline: return "TreeSitterMarkdown_TreeSitterMarkdownInline"
    case .bash: return "TreeSitterBash_TreeSitterBash"
    case .html: return "TreeSitterHTML_TreeSitterHTML"
    case .css: return "TreeSitterCSS_TreeSitterCSS"
    case .sql: return "TreeSitterSql_TreeSitterSql"
    case .make: return "TreeSitterMake_TreeSitterMake"
    case .gitignore: return "TreeSitterGitignore_TreeSitterGitignore"
    case .dockerfile: return "TreeSitterDockerfile_TreeSitterDockerfile"
    }
  }
}

/// The extension/filename → grammar registry, plus the skip-list and byte cap. Pure and
/// synchronous so `detect` is trivially unit-testable; `nil` always means "render plain".
public enum SyntaxLanguage {
  /// Files at or above this size are never parsed (a 100MB file behind a 1-line diff would stall
  /// the parse and the byte↔offset arrays). The caller falls back to plain. Matches the diff
  /// runner's own 4MB output cap intent — we never parse far more than the diff itself showed.
  public static let byteCap = 2 * 1024 * 1024

  /// Lowercased file extension → grammar.
  public static let byExtension: [String: GrammarID] = [
    "swift": .swift,
    "go": .go,
    "rb": .ruby, "rake": .ruby, "gemspec": .ruby, "ru": .ruby,
    "js": .javascript, "jsx": .javascript, "mjs": .javascript, "cjs": .javascript,
    "ts": .typescript, "mts": .typescript, "cts": .typescript,
    "tsx": .tsx,
    "py": .python, "pyi": .python, "pyw": .python,
    "json": .json, "jsonc": .json,
    "yml": .yaml, "yaml": .yaml,
    "toml": .toml,
    "md": .markdown, "markdown": .markdown,
    "sh": .bash, "bash": .bash, "zsh": .bash,
    "html": .html, "htm": .html, "xhtml": .html,
    "css": .css,
    "sql": .sql,
    "mk": .make, "mak": .make, "make": .make,
    "dockerfile": .dockerfile, "containerfile": .dockerfile,
  ]

  /// Exact (case-sensitive) filename → grammar, for extension-less or specially-named files.
  public static let byFilename: [String: GrammarID] = [
    "Gemfile": .ruby, "Rakefile": .ruby, "Guardfile": .ruby, "Podfile": .ruby, "Brewfile": .ruby,
    ".bashrc": .bash, ".bash_profile": .bash, ".zshrc": .bash, ".zprofile": .bash,
    ".profile": .bash, ".env": .bash,
    ".gitignore": .gitignore, ".worktreeinclude": .gitignore,
    "Makefile": .make, "makefile": .make, "GNUmakefile": .make,
    "Dockerfile": .dockerfile, "dockerfile": .dockerfile,
    "Containerfile": .dockerfile, "containerfile": .dockerfile,
  ]

  /// Name prefixes of a Dockerfile for one stage or environment (`Dockerfile.dev`), any case.
  static let dockerfilePrefixes = ["dockerfile.", "containerfile."]

  /// Exact filenames that must render plain even though their extension would otherwise match a
  /// grammar — lockfiles (huge, machine-generated, no value highlighted) and friends.
  public static let skipFilenames: Set<String> = [
    "package-lock.json", "Gemfile.lock", "Cargo.lock", "yarn.lock", "pnpm-lock.yaml",
    "go.sum", "Package.resolved", "composer.lock", "poetry.lock", "flake.lock",
  ]

  /// Lowercased extensions that always render plain: data dumps, vector art, minified bundles,
  /// sourcemaps. Double extensions (`min.js`, `min.css`) are matched before the bare extension.
  public static let skipExtensions: Set<String> = ["csv", "tsv", "svg", "min.js", "min.css", "map"]

  /// Grammar for a file, trying the path first (extension / known filename), then the **shebang** on
  /// the first line for an extension-less script (`#!/bin/bash`, `#!/usr/bin/env python3`). `nil` ⇒
  /// render plain. Used by the file viewer, which has the content to sniff.
  public static func grammar(forPath path: String, firstLine: String?) -> GrammarID? {
    if let g = grammar(forPath: path) { return g }
    if let firstLine, let g = grammar(forShebang: firstLine) { return g }
    return nil
  }

  /// Map a shebang line to a grammar. Resolves the interpreter basename — unwrapping
  /// `/usr/bin/env [flags] <interp>` — and strips a version suffix (`python3.11` → python). Returns
  /// `nil` for a non-shebang line or an unknown interpreter. Pure + unit-tested.
  public static func grammar(forShebang line: String) -> GrammarID? {
    guard line.hasPrefix("#!") else { return nil }
    let tokens = line.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(
      String.init)
    guard var interpreter = tokens.first.map({ ($0 as NSString).lastPathComponent }) else {
      return nil
    }
    // `env` defers to the first non-flag argument (its `-S`/`-i`… options are skipped).
    if interpreter == "env" {
      guard let next = tokens.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return nil }
      interpreter = (next as NSString).lastPathComponent
    }
    // Trim any trailing CR (a CRLF first line) / whitespace before matching.
    let name = interpreter.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if ["bash", "sh", "zsh", "dash", "ksh"].contains(name) { return .bash }
    if name.hasPrefix("python") { return .python }
    if name.hasPrefix("ruby") { return .ruby }
    if name.hasPrefix("node") || name == "nodejs" { return .javascript }
    return nil
  }

  /// Names a Markdown code fence gives a language that are neither a grammar's name nor one of its
  /// file extensions.
  static let injectionAliases: [String: GrammarID] = [
    "shell": .bash, "console": .bash, "golang": .go, "node": .javascript, "jsonc": .json,
    "makefile": .make,
  ]

  /// The grammar an injection names: a code fence's language (`swift`, `js`, `Python`) or a query's
  /// `#set! injection.language`. Its first word, case aside; nil for a language not bundled.
  public static func grammar(forInjectionName name: String) -> GrammarID? {
    guard
      let word = name.split(whereSeparator: { $0.isWhitespace || $0 == "{" || $0 == "," }).first
    else { return nil }
    let key = word.lowercased()
    return GrammarID(rawValue: key) ?? byExtension[key] ?? injectionAliases[key]
  }

  /// Grammar for a single path, honouring the skip-list. `nil` if skip-listed or unknown.
  public static func grammar(forPath path: String) -> GrammarID? {
    let name = (path as NSString).lastPathComponent
    if skipFilenames.contains(name) { return nil }
    // A dotenv suffix names an environment, not a file format.
    if name.hasPrefix(".env.") { return .bash }

    let lowerName = name.lowercased()
    // Double extensions first (`.min.js`, `.min.css`) so a minified bundle is skipped before its
    // bare `js`/`css` would match.
    if let dot = lowerName.firstIndex(of: ".") {
      let fullExt = String(lowerName[lowerName.index(after: dot)...])
      if skipExtensions.contains(fullExt) { return nil }
    }

    if let g = byFilename[name] { return g }
    // BuildKit reads `Dockerfile.dockerignore` as that Dockerfile's ignore file, not a Dockerfile.
    if dockerfilePrefixes.contains(where: lowerName.hasPrefix),
      !lowerName.hasSuffix(".dockerignore")
    {
      return .dockerfile
    }

    let ext = (lowerName as NSString).pathExtension
    if skipExtensions.contains(ext) { return nil }
    return byExtension[ext]
  }
}
