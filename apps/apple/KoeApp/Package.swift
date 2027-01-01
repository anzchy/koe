// swift-tools-version: 6.0
import PackageDescription

// KoeAppCore holds state and wording without SwiftUI, so it is testable on its
// own. It is also the only target that talks to KoeKit.
let package = Package(
    name: "KoeApp",
    platforms: [.macOS("26.0")],
    products: [.library(name: "KoeAppUI", targets: ["KoeAppUI", "KoeAppCore"])],
    dependencies: [.package(path: "../KoeKit")],
    targets: [
        .target(name: "KoeAppCore", dependencies: [
            .product(name: "KoeProtocol", package: "KoeKit"),
            .product(name: "KoeSession", package: "KoeKit"),
            .product(name: "KoeDownload", package: "KoeKit"),
            .product(name: "KoeTransport", package: "KoeKit"),
            .product(name: "KoeStore", package: "KoeKit")
        ]),
        .target(name: "KoeAppUI", dependencies: ["KoeAppCore"]),
        .testTarget(name: "KoeAppTests", dependencies: ["KoeAppCore", "KoeAppUI"], path: "Tests", exclude: ["DownloadProcessHarness"]),
        // Started and killed by the tests. Not part of the app; empty in Release.
        .executableTarget(name: "DownloadProcessHarness", dependencies: ["KoeAppCore"], path: "Tests/DownloadProcessHarness")
    ],
    swiftLanguageModes: [.v6]
)
