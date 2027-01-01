// swift-tools-version: 6.0
import PackageDescription

// KoeAppCore holds state and wording without SwiftUI, so it is testable on its
// own. KoeKit is added here by the first ticket that calls it.
let package = Package(
    name: "KoeApp",
    platforms: [.macOS("26.0")],
    products: [.library(name: "KoeAppUI", targets: ["KoeAppUI", "KoeAppCore"])],
    targets: [
        .target(name: "KoeAppCore"),
        .target(name: "KoeAppUI", dependencies: ["KoeAppCore"]),
        .testTarget(name: "KoeAppTests", dependencies: ["KoeAppCore", "KoeAppUI"], path: "Tests")
    ],
    swiftLanguageModes: [.v6]
)
