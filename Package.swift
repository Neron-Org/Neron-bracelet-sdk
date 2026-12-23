// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "NeronBracelet",
  platforms: [.iOS(.v15), .macOS(.v12)],
  products: [
    .library(name: "NeronBracelet", targets: ["NeronBracelet"]),
    .library(name: "NeronBraceletDemo", targets: ["NeronBraceletDemo"]),
  ],
  targets: [
    .target(name: "NeronBracelet"),
    .target(name: "NeronBraceletDemo", dependencies: ["NeronBracelet"]),
    .testTarget(name: "NeronBraceletTests", dependencies: ["NeronBracelet"]),
  ]
)
