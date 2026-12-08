// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "EngineSpike",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(path: "../vendor/CodeEditTextView"),
    .package(path: "../vendor/STTextView"),
    .package(path: "/Users/joelmoss/dev/workroom/macapp/Packages/TreeSitter"),
    .package(
      url: "https://github.com/alex-pinkus/tree-sitter-swift",
      revision: "82bb3a533e0801fd2bbaa11dc49676e10bf41948"),
  ],
  targets: [
    .executableTarget(
      name: "EngineSpike",
      dependencies: [
        .product(name: "CodeEditTextView", package: "CodeEditTextView"),
        .product(name: "STTextView", package: "STTextView"),
        .product(name: "TreeSitter", package: "TreeSitter"),
        .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
      ],
      swiftSettings: [.swiftLanguageMode(.v5)])
  ]
)
