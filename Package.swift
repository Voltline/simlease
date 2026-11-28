// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "simlease",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "simlease", targets: ["simlease"]),
    ],
    targets: [
        .target(name: "SimleaseCore"),
        .executableTarget(name: "simlease", dependencies: ["SimleaseCore"]),
        .testTarget(name: "SimleaseCoreTests", dependencies: ["SimleaseCore"]),
    ],
    swiftLanguageModes: [.v5]
)
