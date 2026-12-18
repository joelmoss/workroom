// swift-tools-version: 6.0
// Upstream has no Swift binding or highlight query. Only src/ and LICENSE are vendored.
// Source: https://github.com/shunsambongi/tree-sitter-gitignore/tree/f4685bf11ac466dd278449bcfe5fd014e94aa504
import PackageDescription

let package = Package(
  name: "TreeSitterGitignore",
  products: [.library(name: "TreeSitterGitignore", targets: ["TreeSitterGitignore"])],
  targets: [
    .target(
      name: "TreeSitterGitignore",
      path: ".",
      sources: ["src/parser.c"],
      resources: [.copy("queries")],
      publicHeadersPath: "bindings/swift",
      cSettings: [.headerSearchPath("src")])
  ],
  cLanguageStandard: .c11
)
