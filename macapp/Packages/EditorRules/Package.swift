// swift-tools-version: 6.0
//
// `.editorconfig`, indentation detection and the precedence that resolves a file tab's
// indentation and save rules (#900, ADR 0091). Foundation only, no app state.
// Its tests run with plain `swift test` (`make app-package-test`), with no app host.
import PackageDescription

let package = Package(
  name: "EditorRules",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "EditorRules", targets: ["EditorRules"])
  ],
  targets: [
    .target(name: "EditorRules"),
    .testTarget(name: "EditorRulesTests", dependencies: ["EditorRules"]),
  ]
)
