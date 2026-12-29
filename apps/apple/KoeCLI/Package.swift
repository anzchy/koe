// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KoeCLI",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "KoeCLI", targets: ["KoeCLI"])],
    dependencies: [.package(path: "../KoeKit")],
    targets: [.executableTarget(name: "KoeCLI", dependencies: [
        .product(name: "KoeTestSupport", package: "KoeKit"),
        .product(name: "KoeStore", package: "KoeKit"),
        .product(name: "KoeDownload", package: "KoeKit")
    ]),
        .testTarget(name: "KoeCLITests", dependencies: [
            .product(name: "KoeStore", package: "KoeKit"),
            .product(name: "KoeDownload", package: "KoeKit")
        ], path: "Tests/KoeCLITests")
    ],
    swiftLanguageModes: [.v6]
)
