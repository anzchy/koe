// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KoeKit",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: ["KoeProtocol", "KoeTransport", "KoeSession", "KoeDownload", "KoeTestSupport"].map {
        .library(name: $0, targets: [$0])
    },
    targets: [
        .target(name: "KoeProtocol"),
        .target(name: "KoeTransport", dependencies: ["KoeProtocol"]),
        .target(name: "KoeSession", dependencies: ["KoeProtocol", "KoeTransport"]),
        .target(name: "KoeDownload", dependencies: ["KoeProtocol", "KoeTransport", "KoeSession"]),
        .target(name: "KoeTestSupport", dependencies: ["KoeProtocol", "KoeTransport", "KoeSession", "KoeDownload"]),
        .testTarget(name: "KoeKitTests", dependencies: ["KoeProtocol", "KoeTransport", "KoeSession", "KoeDownload", "KoeTestSupport"])
    ],
    swiftLanguageModes: [.v6]
)
