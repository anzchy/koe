// swift-tools-version: 6.0
import PackageDescription

// 一次性实验，只服务 #79；App 与 KoeKit 不得依赖本包。
let package = Package(
    name: "MacOSWiFiSwitch", platforms: [.macOS("26.0")],
    targets: [
        .target(name: "WiFiSwitchCore"),
        .executableTarget(name: "wifi-switch-probe", dependencies: ["WiFiSwitchCore"]),
        .testTarget(name: "WiFiSwitchCoreTests", dependencies: ["WiFiSwitchCore"])
    ], swiftLanguageModes: [.v6])
