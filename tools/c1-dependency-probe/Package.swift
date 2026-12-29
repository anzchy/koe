// swift-tools-version: 6.0
import PackageDescription

var probeTargets: [Target] = [
    .target(name: "C1GRDBProbe", dependencies: [.product(name: "GRDB", package: "GRDB.swift")])
]
#if os(macOS)
probeTargets += [
    .executableTarget(name: "C1GRDBProbeCLI", dependencies: ["C1GRDBProbe"]),
    .testTarget(name: "C1GRDBProbeTests", dependencies: ["C1GRDBProbe"])
]
#endif
var probeProducts: [Product] = [.library(name: "C1GRDBProbe", targets: ["C1GRDBProbe"])]
#if os(macOS)
probeProducts.append(.executable(name: "C1GRDBProbeCLI", targets: ["C1GRDBProbeCLI"]))
#endif
let package = Package(
    name: "C1DependencyProbe", platforms: [.macOS("26.0"), .iOS("26.0")],
    products: probeProducts,
    dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")],
    targets: probeTargets, swiftLanguageModes: [.v6])
