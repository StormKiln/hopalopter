// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "MWPKit",
  platforms: [.iOS("27.0"), .macOS("27.0")],
  products: [
    .library(name: "MWPKit", targets: ["MWPKit"])
  ],
  dependencies: [
    .package(path: "../MWPCore")
  ],
  targets: [
    .target(
      name: "MWPKit",
      dependencies: [.product(name: "MWPCore", package: "MWPCore")]
    ),
    .testTarget(
      name: "MWPKitTests", dependencies: ["MWPKit"], resources: [.process("Fixtures")]),
  ],
  swiftLanguageModes: [.v6]
)
