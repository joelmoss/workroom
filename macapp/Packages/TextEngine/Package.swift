// swift-tools-version: 6.0
//
// The text engine file tabs edit on (ADR 0087): our own fork of CodeEditTextView. VENDOR.md names
// the upstream commit it came from and lists what we changed. It has no dependencies: upstream's
// TextStory and swift-collections were used for one struct and one queue, which live here now.
import PackageDescription

let package = Package(
  name: "TextEngine",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "TextEngine", targets: ["TextEngine"])
  ],
  targets: [
    .target(
      name: "TextEngine",
      dependencies: ["TextEngineObjC"],
      swiftSettings: [.swiftLanguageMode(.v5)]),
    .target(name: "TextEngineObjC", publicHeadersPath: "include"),
    .testTarget(
      name: "TextEngineTests", dependencies: ["TextEngine"],
      swiftSettings: [.swiftLanguageMode(.v5)]),
    // The performance budgets: release builds only, from `make app-bench-text-engine`.
    .testTarget(
      name: "TextEnginePerformanceTests", dependencies: ["TextEngine"],
      swiftSettings: [.swiftLanguageMode(.v5)]),
  ]
)
