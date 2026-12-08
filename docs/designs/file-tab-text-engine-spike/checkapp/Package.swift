// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "EditorCheck",
  platforms: [.macOS(.v15)],
  dependencies: [.package(path: "../vendor/CodeEditTextView")],
  targets: [
    .executableTarget(
      name: "EditorCheck",
      dependencies: [.product(name: "CodeEditTextView", package: "CodeEditTextView")],
      swiftSettings: [.swiftLanguageMode(.v5)])
  ]
)
