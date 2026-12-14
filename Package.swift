// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NeuralLightStudio",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [
        .library(name: "StudioKit", targets: ["StudioKit"]),
        .library(name: "CompanionLink", targets: ["CompanionLink"]),
        .library(name: "CaptureTransfer", targets: ["CaptureTransfer"]),
        .library(name: "CompanionFormat", targets: ["CompanionFormat"]),
        .library(name: "CompanionFixtures", targets: ["CompanionFixtures"]),
        .executable(name: "neural-light", targets: ["CommandLineTool"])
    ],
    targets: [
        .target(name: "LightRuntime", path: "Runtime", exclude: ["nlight_decode.metal"], publicHeadersPath: "."),
        .target(name: "Baker", dependencies: ["LightRuntime"], path: "Sources/Baker"),
        .target(name: "CompanionFormat", path: "Sources/CompanionFormat"),
        .target(name: "CompanionFixtures", dependencies: ["CompanionFormat"], path: "Sources/CompanionFixtures"),
        .target(name: "CompanionLink", path: "Sources/CompanionLink"),
        .target(name: "CaptureTransfer", dependencies: ["CompanionFormat", "CompanionLink"], path: "Sources/CaptureTransfer"),
        .testTarget(name: "CompanionLinkTests", dependencies: ["CompanionLink"], path: "Tests/CompanionLinkTests"),
        .target(name: "StudioKit", dependencies: ["Baker","LightRuntime","CompanionFormat"], path: "Sources/Kit"),
        .executableTarget(name: "CommandLineTool", dependencies: ["StudioKit"], path: "Sources/CLI"),
        .testTarget(name: "KitTests", dependencies: ["CompanionLink", "CaptureTransfer", "StudioKit","CompanionFixtures"], path: "Tests/KitTests"),
        .testTarget(name: "CompanionFormatTests", dependencies: ["CompanionFormat","CompanionFixtures"],
                    path: "Tests/CompanionFormatTests")
    ]
)
