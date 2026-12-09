// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "Murmur",
  platforms: [.macOS(.v26)],
  targets: [
    .executableTarget(
      name: "Murmur",
      swiftSettings: [
        .swiftLanguageMode(.v6)
      ]
    ),
    .testTarget(
      name: "MurmurTests",
      dependencies: ["Murmur"],
      swiftSettings: [
        .swiftLanguageMode(.v6)
      ]
    ),
  ]
)
