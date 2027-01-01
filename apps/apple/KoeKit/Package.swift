// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KoeKit",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: ["KoeProtocol", "KoeTransport", "KoeSession", "KoeDownload", "KoeStore", "KoeTestSupport"].map {
        .library(name: $0, targets: [$0])
    },
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")
    ],
    targets: [
        .target(name: "KoeProtocol"),
        .target(name: "KoeTransport", dependencies: ["KoeProtocol"]),
        .target(name: "KoeSession", dependencies: ["KoeProtocol", "KoeTransport"]),
        .target(name: "KoeDownload", dependencies: ["KoeProtocol", "KoeTransport", "KoeSession"]),
        .target(name: "KoeStore", dependencies: ["KoeDownload", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "KoeTestSupport", dependencies: ["KoeProtocol", "KoeTransport", "KoeSession", "KoeDownload"]),
        .testTarget(name: "KoeKitTests", dependencies: ["KoeProtocol", "KoeTransport", "KoeSession", "KoeDownload", "KoeTestSupport"], path: "Tests/KoeKitTests"),
        .testTarget(name: "KoeStoreTests", dependencies: ["KoeStore", "KoeDownload", "KoeTestSupport"], path: "Tests/KoeStoreTests")
    ],
    swiftLanguageModes: [.v6]
)

// This isolated synthetic helper is a host test fixture, never an iOS product.
#if os(macOS)
package.products.append(.executable(name: "RetentionProcessHarness", targets: ["RetentionProcessHarness"]))
package.targets.append(.executableTarget(name: "RetentionProcessHarness", dependencies: ["KoeStore", "KoeDownload"], path: "Tests/RetentionProcessHarness"))
#endif
