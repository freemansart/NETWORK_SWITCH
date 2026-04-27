// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NetworkSwitch",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "NetworkSwitch",
            targets: ["NetworkSwitch"]
        )
    ],
    targets: [
        .executableTarget(
            name: "NetworkSwitch"
        )
    ]
)
