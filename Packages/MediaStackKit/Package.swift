// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MediaStackKit",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MediaStackKit", targets: ["MediaStackKit"])
    ],
    targets: [
        .target(name: "MediaStackKit"),
        .testTarget(name: "MediaStackKitTests", dependencies: ["MediaStackKit"]),
    ],
    swiftLanguageModes: [.v6]
)
