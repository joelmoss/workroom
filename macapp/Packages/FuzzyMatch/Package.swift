// swift-tools-version: 6.0
//
// The matcher and ranker behind Go to File (#903): fuzzy, smart-case, space-separated terms,
// scored by a best-alignment pass that favours file names, word starts and consecutive runs, with
// a `path:line:column` suffix parsed off the query. Foundation only, no app state.
// The target is built with `-O` even in debug, because Go to File types over 100,000 paths within
// a frame and `make app-package-test` builds debug; its tests run with plain `swift test`
// (`make app-package-test`), with no app host.
import PackageDescription

let package = Package(
  name: "FuzzyMatch",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "FuzzyMatch", targets: ["FuzzyMatch"])
  ],
  targets: [
    .target(
      name: "FuzzyMatch",
      swiftSettings: [.unsafeFlags(["-O"])]),
    .testTarget(name: "FuzzyMatchTests", dependencies: ["FuzzyMatch"]),
  ]
)
