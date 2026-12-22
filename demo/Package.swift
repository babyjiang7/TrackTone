// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "EqDemo",
    platforms: [
        .macOS("14.2")
    ],
    targets: [
        .executableTarget(
            name: "EqDemo",
            path: "Sources/EqDemo"
        ),
        .executableTarget(
            name: "OutputSwitch",
            path: "Sources/OutputSwitch"
        )
    ]
)
