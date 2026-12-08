// swift-tools-version: 6.0
//
// The text engine file tabs edit on (ADR 0087): our own fork of CodeEditTextView. VENDOR.md names
// the upstream commit it came from and lists what we changed.
import PackageDescription

let package = Package(
  name: "TextEngine",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "CodeEditTextView", targets: ["CodeEditTextView"])
  ],
  dependencies: [
    .package(url: "https://github.com/ChimeHQ/TextStory", from: "0.9.0"),
    .package(url: "https://github.com/apple/swift-collections.git", .upToNextMajor(from: "1.0.0")),
  ],
  targets: [
    .target(
      name: "CodeEditTextView",
      dependencies: [
        "TextStory",
        .product(name: "Collections", package: "swift-collections"),
        "CodeEditTextViewObjC",
      ],
      path: "Sources/TextEngine",
      swiftSettings: [.swiftLanguageMode(.v5)]),
    .target(
      name: "CodeEditTextViewObjC", path: "Sources/TextEngineObjC", publicHeadersPath: "include"),
    .testTarget(
      name: "CodeEditTextViewTests", dependencies: ["CodeEditTextView"],
      path: "Tests/TextEngineTests",
      swiftSettings: [.swiftLanguageMode(.v5)]),
  ]
)
