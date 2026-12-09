// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "MWPCore",
  platforms: [.iOS("27.0"), .macOS("27.0")],
  products: [
    .library(name: "MWPCore", targets: ["MWPCore"])
  ],
  targets: [
    .target(name: "MWPCore"),
    .testTarget(
      name: "MWPCoreTests",
      dependencies: ["MWPCore"],
      resources: [.process("Fixtures")]
    ),
  ],
  swiftLanguageModes: [.v6]
)
