// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "KoeProbe", platforms: [.macOS("26.0")],
    products: [.library(name: "KoeProbeCore", targets: ["KoeProbeCore"])],
    dependencies: [.package(path: "../KoeKit")], targets: [
        .target(name: "KoeProbeCore", dependencies: [.product(name: "KoeSession", package: "KoeKit"), .product(name: "KoeTransport", package: "KoeKit"), .product(name: "KoeProtocol", package: "KoeKit"), .product(name: "KoeDownload", package: "KoeKit")], path: "Core"),
        .testTarget(name: "KoeProbeTests", dependencies: ["KoeProbeCore", .product(name: "KoeTestSupport", package: "KoeKit")], path: "Tests")
    ], swiftLanguageModes: [.v6])
