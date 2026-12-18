// swift-tools-version: 6.0
// Upstream has no Swift binding or highlight query. Only src/ and LICENSE are vendored.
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
