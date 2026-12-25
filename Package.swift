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
            url: "https://github.com/retrace-sdk/retrace/releases/download/v0.1.1/RetraceFFI-v0.1.1.xcframework.zip",
            checksum: "b7e2a50e533f6f47e25da8657742f9eab383d37741220fbb52e8debc5e0a51f4"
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
