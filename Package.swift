// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CodexQuota",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "CodexQuotaCore", targets: ["CodexQuotaCore"]),
        .library(name: "CodexQuotaFans", targets: ["CodexQuotaFans"]),
        .executable(name: "CodexQuotaApp", targets: ["CodexQuotaApp"]),
        .executable(name: "CodexQuotaTests", targets: ["CodexQuotaTests"])
    ],
    targets: [
        .target(
            name: "CodexQuotaCore"
        ),
        .target(name: "CodexQuotaFans"),
        .executableTarget(
            name: "CodexQuotaApp",
            dependencies: ["CodexQuotaCore", "CodexQuotaFans"]
        ),
        .executableTarget(
            name: "CodexQuotaTests",
            dependencies: ["CodexQuotaCore", "CodexQuotaFans"],
            path: "Tests/CodexQuotaTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
