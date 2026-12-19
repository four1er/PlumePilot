// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PlumePilot",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PlumeCore", targets: ["PlumeCore"]),
        .executable(name: "PlumePilot", targets: ["PlumePilot"]),
    ],
    targets: [
        .target(name: "PlumeCore"),
        .executableTarget(name: "PlumePilot", dependencies: ["PlumeCore"]),
        .executableTarget(name: "PlumeChecks", dependencies: ["PlumeCore"]),
    ],
    swiftLanguageModes: [.v6]
)
