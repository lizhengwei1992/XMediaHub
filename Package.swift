// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XMediaHub",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "XMediaHub", targets: ["XMediaHub"])],
    targets: [.systemLibrary(name: "CSQLite"),
              .executableTarget(name: "XMediaHub", dependencies: ["CSQLite"]),
              .testTarget(name: "XMediaHubTests", dependencies: ["XMediaHub"], path: "Tests")],
    swiftLanguageModes: [.v5]
)
