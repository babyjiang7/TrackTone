// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "EqDemo",
    platforms: [
        .macOS("14.2")
    ],
    targets: [
        .target(
            name: "AtomicSupport",
            path: "Sources/AtomicSupport",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "EqDemo",
            dependencies: ["AtomicSupport"],
            path: "Sources/EqDemo"
        ),
        .executableTarget(
            name: "OutputSwitch",
            path: "Sources/OutputSwitch"
        )
    ]
)
