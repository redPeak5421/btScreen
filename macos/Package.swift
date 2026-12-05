// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "btScreen",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "BTScreenCore", targets: ["BTScreenCore"]),
        .library(name: "BTScreenBluetooth", targets: ["BTScreenBluetooth"]),
        .library(name: "BTScreenLAN", targets: ["BTScreenLAN"]),
        .library(name: "BTScreenInput", targets: ["BTScreenInput"]),
        .library(name: "BTScreenTransfer", targets: ["BTScreenTransfer"]),
        .library(name: "BTScreenUpdate", targets: ["BTScreenUpdate"]),
        .executable(name: "BTScreenDeviceStub", targets: ["BTScreenDeviceStub"]),
        .executable(name: "btScreen", targets: ["btScreenApp"])
    ],
    targets: [
        .target(
            name: "BTScreenCore",
            path: "Sources/BTScreenCore"
        ),
        .target(
            name: "BTScreenBluetooth",
            dependencies: ["BTScreenCore"],
            path: "Sources/BTScreenBluetooth",
            linkerSettings: [
                .linkedFramework("IOBluetooth"),
                .linkedFramework("IOBluetoothUI"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("Foundation")
            ]
        ),
        .target(
            name: "BTScreenLAN",
            dependencies: ["BTScreenCore", "BTScreenTransfer"],
            path: "Sources/BTScreenLAN",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Foundation")
            ]
        ),
        .target(
            name: "BTScreenInput",
            dependencies: ["BTScreenCore"],
            path: "Sources/BTScreenInput",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("IOBluetooth")
            ]
        ),
        .target(
            name: "BTScreenTransfer",
            dependencies: ["BTScreenCore"],
            path: "Sources/BTScreenTransfer",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("AppKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("CoreWLAN")
            ]
        ),
        .target(
            name: "BTScreenUpdate",
            dependencies: ["BTScreenCore"],
            path: "Sources/BTScreenUpdate",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "BTScreenDeviceStub",
            dependencies: ["BTScreenCore"],
            path: "Sources/BTScreenDeviceStub",
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "btScreenApp",
            dependencies: [
                "BTScreenCore",
                "BTScreenBluetooth",
                "BTScreenLAN",
                "BTScreenInput",
                "BTScreenTransfer",
                "BTScreenUpdate"
            ],
            path: "Sources/btScreenApp",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("IOBluetoothUI"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .testTarget(
            name: "BTScreenCoreTests",
            dependencies: [
                "BTScreenCore",
                "BTScreenBluetooth",
                "BTScreenLAN",
                "BTScreenInput",
                "BTScreenTransfer",
                "BTScreenUpdate"
            ],
            path: "Tests/BTScreenCoreTests"
        )
    ]
)
