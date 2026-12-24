// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KoeCLI",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "KoeCLI", targets: ["KoeCLI"])],
    dependencies: [.package(path: "../KoeKit")],
    targets: [.executableTarget(name: "KoeCLI", dependencies: [
        .product(name: "KoeTestSupport", package: "KoeKit")
    ])],
    swiftLanguageModes: [.v6]
)
