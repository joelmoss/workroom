// swift-tools-version: 6.0
//
// The app and daemon share the session frame and control payload formats (ADR 0005).
// Keep the Swift and Rust codecs in step with testdata/contracts/frames.tsv.
import PackageDescription

let package = Package(
  name: "WorkroomWire",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "WorkroomWire", targets: ["WorkroomWire"])
  ],
  targets: [
    .target(name: "WorkroomWire"),
    .testTarget(name: "WorkroomWireTests", dependencies: ["WorkroomWire"]),
  ]
)
