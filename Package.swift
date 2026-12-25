// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Retrace",
    platforms: [
        .iOS(.v13),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "Retrace",
            targets: ["Retrace"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "RetraceFFI",
            url: "https://github.com/retrace-sdk/retrace/releases/download/v0.1.0/RetraceFFI-v0.1.0.xcframework.zip",
            checksum: "9f65aaf8f7d3c9c119071ecae75d2019e55eb8949377de2c6cd2a126be597a4c"
        ),
        .target(
            name: "Retrace",
            dependencies: ["RetraceFFI"],
            resources: [
                .copy("PrivacyInfo.xcprivacy"),
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
            ]
        ),
        .testTarget(
            name: "RetraceTests",
            dependencies: ["Retrace"]
        ),
    ]
)
